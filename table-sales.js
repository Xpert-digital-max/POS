(function(root){
'use strict';
const C=root.NPXTableSalesCore;
const money=n=>new Intl.NumberFormat('th-TH',{style:'currency',currency:'THB'}).format(n/100);
const time=v=>v?new Intl.DateTimeFormat('th-TH',{timeZone:'Asia/Bangkok',dateStyle:'short',timeStyle:'short'}).format(new Date(v)):'ไม่มีเวลาปิด';
const E=C.escape;
const methodName=m=>({cash:'เงินสด',transfer:'เงินโอน',other:'ไม่ระบุวิธี'})[m];
function summaryText(snapshot,compact=false){
 const {model:m,range:r}=snapshot,t=m.totals;
 const rows=['📊 สรุปยอดขายลงโต๊ะ',snapshot.store,'สาขา: '+snapshot.branchLabel,'วันขาย: '+r.from+' ถึง '+r.to,'เวลา: 06:00 ถึงก่อน 06:00 วันถัดไป','',
  'ยอดรับชำระสุทธิ: '+money(t.net),'จำนวนบิลที่ปิด: '+t.count+' บิล','เงินสด: '+money(t.cash),'เงินโอน: '+money(t.transfer),'ไม่ระบุวิธีชำระ: '+money(t.other),'ยอดก่อนส่วนลด: '+money(t.gross),'ส่วนลดท้ายบิล: '+money(t.discount),'เฉลี่ยต่อบิล: '+money(t.count?Math.round(t.net/t.count):0),'',
  'บิลเปิดยังไม่ชำระ: '+t.pendingCount+' บิล / '+money(t.pending),'ชำระแล้วรอปิดโต๊ะ: '+t.paidOpenCount+' บิล / '+money(t.paidOpen)];
 if(m.undated.length)rows.push('บิลเก่าไม่มีเวลาปิด: '+m.undated.length+' บิล (ไม่รวมในยอดตามวันที่)');
 if(m.unconfirmed.length)rows.push('บิลปิดยังไม่ยืนยันชำระ: '+m.unconfirmed.length+' บิล (ไม่รวมยอดรับชำระ)');
 if(!compact&&m.products.length){rows.push('','ขายดี (ยอดก่อนส่วนลดท้ายบิล):');for(const p of m.products.slice(0,5))rows.push(p.name+' • '+p.qty+' รายการ • '+money(p.gross));}
 rows.push('','ข้อมูลเมื่อ: '+time(snapshot.loadedAt),'เฉพาะลงโต๊ะ ไม่รวม Takeaway','ไม่มีข้อมูลบัญชีเครดิต/คืนเงินที่ยังไม่บันทึก','รายงานนี้ไม่ได้ปิดวันขาย');
 return rows.filter(v=>v!==undefined&&v!==null).join('\n');
}
function lineShareUrl(text){
 // Public app landing page only: never share the current URL's vid, PIN, token or query string.
 const url=new URL('https://social-plugins.line.me/lineit/share');
 url.searchParams.set('url','https://xpert-digital-max.github.io/POS/dashboard.html');
 url.searchParams.set('text',text);if(url.toString().length>7000)throw Error('ข้อความรายงานยาว กรุณาใช้ปุ่มคัดลอกรายงานแล้ววางในกลุ่ม LINE');return url.toString();
}
function reportDocument(snapshot,format){
 if(!['a4','pos80'].includes(format))throw Error('รูปแบบกระดาษไม่ถูกต้อง');
 const m=snapshot.model,t=m.totals;
 const row=(label,value)=>`<div class="sumrow"><span>${E(label)}</span><b>${E(value)}</b></div>`;
 const branchName=id=>snapshot.data.branches.find(b=>b.id===id)?.branch_name||'โต๊ะเดิม/ไม่ระบุสาขา';
 const headers=`<h1>${E(snapshot.store)}</h1><h2>รายงานยอดขายลงโต๊ะ</h2><p>${E(snapshot.branchLabel)}<br>วันขาย ${E(snapshot.range.from)} ถึง ${E(snapshot.range.to)}<br>06:00–ก่อน 06:00 วันถัดไป (เวลาไทย)</p>`;
 const summary=[['ยอดรับชำระสุทธิ',money(t.net)],['จำนวนบิลที่ปิด',t.count+' บิล'],['เงินสด',money(t.cash)],['เงินโอน',money(t.transfer)],['ไม่ระบุวิธีชำระ',money(t.other)],['ยอดก่อนส่วนลด',money(t.gross)],['ส่วนลดท้ายบิล',money(t.discount)],['เฉลี่ยต่อบิล',money(t.count?Math.round(t.net/t.count):0)]].map(x=>row(...x)).join('');
 const pending=`<h3>บิลที่ยังต้องจัดการ (ทุกวันขาย)</h3>${row('ยังไม่ชำระ '+t.pendingCount+' บิล',money(t.pending))}${row('ชำระแล้วรอปิด '+t.paidOpenCount+' บิล',money(t.paidOpen))}`;
 const notes=`<p>บิลเก่าไม่มีเวลาปิด ${m.undated.length} บิล / บิลปิดยังไม่ยืนยันชำระ ${m.unconfirmed.length} บิล ไม่รวมในยอดรับชำระตามวันที่</p><p>ข้อมูลเมื่อ ${E(time(snapshot.loadedAt))}<br>เฉพาะลงโต๊ะ ไม่รวม Takeaway<br>ยังไม่มีข้อมูลบัญชีเครดิต/คืนเงินที่ไม่ได้บันทึก<br>รายงานนี้ไม่ได้ปิดวันขาย</p>`;
 const bills=format==='a4'?`<h3>บิลที่ปิดและรับชำระแล้ว</h3><table><thead><tr>${['เลขบิล','โต๊ะ / สาขา','เวลาปิด','ชำระ','ก่อนลด','ส่วนลด','สุทธิ'].map(x=>`<th>${E(x)}</th>`).join('')}</tr></thead><tbody>${m.bills.map(s=>`<tr><td class="ref">${E(s.ref)}</td><td>${E(s.tableName)}<br>${E(branchName(s.reportBranch))}</td><td>${E(time(s.closed_at))}</td><td>${E(methodName(s.method))}</td><td class="num">${money(s.gross)}</td><td class="num">${money(s.discount)}</td><td class="num">${money(s.net)}</td></tr>`).join('')||'<tr><td colspan="7">ไม่มีรายการ</td></tr>'}</tbody></table>`:'';
 const foods=m.products.length?`<h3>ขายดี ${format==='pos80'?'10 อันดับ':''} (ก่อนส่วนลดท้ายบิล)</h3>${m.products.slice(0,format==='pos80'?10:30).map(p=>row(p.name+' × '+p.qty,money(p.gross))).join('')}`:'';
 const discounts=m.discounts.length?`<h3>ส่วนลดแยกหมวด</h3>${m.discounts.map(d=>row(d.category+' ('+d.count+' บิล)',money(d.amount))).join('')}`:'';
 const base=`*{box-sizing:border-box}body{font-family:Tahoma,Arial,sans-serif;color:#000;background:#fff;margin:0}h1{font-size:20px}h2{font-size:18px}h3{font-size:14px;margin-top:18px}p{font-size:12px;line-height:1.5;overflow-wrap:anywhere}.sumrow{display:flex;justify-content:space-between;gap:10px;padding:5px 0;border-bottom:1px dotted #aaa}.sumrow span{overflow-wrap:anywhere}.sumrow b{white-space:nowrap}.num{text-align:right;white-space:nowrap}.ref{overflow-wrap:anywhere;font:10px monospace;max-width:180px}table{width:100%;border-collapse:collapse;font-size:11px}th,td{padding:6px;border-bottom:1px solid #bbb;text-align:left;vertical-align:top}`;
 const sizing=format==='pos80'?'@page{size:80mm auto;margin:2mm}html,body{width:76mm}main{width:72mm;margin:auto}body{font-size:13px}h1,h2{text-align:center}.summary{border-top:2px dashed;border-bottom:2px dashed;padding:8px 0}':'@page{size:A4 landscape;margin:12mm}body{font-size:12px}.summary{max-width:480px;margin-bottom:16px}';
 return `<!doctype html><html lang="th"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>รายงานยอดขาย ${format==='pos80'?'POS80':'A4'}</title><style>${base}${sizing}</style></head><body><main>${headers}<div class="summary">${summary}</div>${format==='pos80'?foods+discounts+bills:bills+foods+discounts}${pending}${notes}</main></body></html>`;
}

async function pages(build){const rows=[];for(let n=0;n<100;n++){const {data,error}=await build().order('id',{ascending:true}).range(n*500,n*500+499);if(error)throw error;if(!Array.isArray(data))throw Error('ไม่สามารถอ่านข้อมูลรายงานได้');rows.push(...data);if(data.length<500)return [...new Map(rows.map(r=>[r.id,r])).values()];}throw Error('ข้อมูลเกิน 50,000 รายการ กรุณาเลือกช่วงวันที่สั้นลง');}
async function loadData(client,vendor,range){
 const base=()=>client.from('table_sessions').select('*').eq('vendor_id',vendor);
 const [branches,tables,sessions,open,undated]=await Promise.all([
  pages(()=>client.from('branches').select('id,branch_name').eq('merchant_id',vendor)),
  pages(()=>client.from('restaurant_tables').select('id,branch_id,table_name').eq('vendor_id',vendor)),
  pages(()=>base().eq('session_status','closed').gte('closed_at',range.start).lt('closed_at',range.end)),
  pages(()=>base().not('session_status','in','(closed,cancelled,canceled)')),
  pages(()=>base().eq('session_status','closed').is('closed_at',null))
 ]);
 return{branches,tables,sessions,open,undated,range};
}
async function loadOrders(client,vendor,ids){const rows=[];for(let i=0;i<ids.length;i+=50)rows.push(...await pages(()=>client.from('table_orders').select('id,table_session_id,items,subtotal,order_status,created_at').eq('vendor_id',vendor).in('table_session_id',ids.slice(i,i+50))));return rows;}
function mount(host,getContext){
 if(!host||host.dataset.salesMounted)return;host.dataset.salesMounted='true';
 const style=document.createElement('style');style.textContent=`.npx-sales{color:#1f2937;font:14px system-ui,sans-serif}.npx-sales *{box-sizing:border-box}.npx-sales .sales-toolbar{display:flex;flex-wrap:wrap;gap:10px;align-items:end}.npx-sales label{display:flex;flex-direction:column;gap:4px}.npx-sales input,.npx-sales select,.npx-sales button{font:inherit;padding:9px;border:1px solid #cbd5e1;border-radius:8px;background:white;color:#1f2937}.npx-sales button{cursor:pointer}.npx-sales button:disabled{opacity:.5;cursor:wait}.npx-sales .sales-cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(165px,1fr));gap:12px;margin:16px 0}.npx-sales .sales-card,.npx-sales .sales-box{background:white;border:1px solid #e2e8f0;border-radius:12px;padding:16px;margin:12px 0}.npx-sales .sales-card strong{display:block;font-size:25px;margin-top:8px}.npx-sales h3{margin:0 0 12px}.npx-sales small,.npx-sales .muted{color:#64748b}.npx-sales .warning{background:#fff7ed;border:1px solid #fed7aa;border-radius:8px;padding:12px;margin:12px 0}.npx-sales table{width:100%;border-collapse:collapse;font-size:13px}.npx-sales th,.npx-sales td{text-align:left;padding:10px;border-bottom:1px solid #e2e8f0;vertical-align:top}.npx-sales .number{text-align:right;white-space:nowrap}.npx-sales .scroll{overflow:auto;max-height:500px}.npx-sales .reference{font-family:monospace;overflow-wrap:anywhere;max-width:240px}.npx-sales .chart-row{display:grid;grid-template-columns:95px 1fr 110px;gap:8px;align-items:center;margin:7px 0}.npx-sales .bar{height:14px;background:#10b981;border-radius:4px;min-width:1px}.npx-sales .two-cols{display:grid;grid-template-columns:repeat(auto-fit,minmax(280px,1fr));gap:14px}.npx-sales .sales-modal{position:fixed;inset:0;z-index:20000;background:#0008;display:flex;align-items:center;justify-content:center;padding:16px}.npx-sales .sales-modal>div{background:#fff;max-width:850px;width:100%;max-height:90vh;overflow:auto;padding:20px;border-radius:12px}.npx-sales summary{cursor:pointer;font-weight:bold;padding:12px 0}`;host.appendChild(style);
 const body=document.createElement('section');body.className='npx-sales';host.appendChild(body);
 body.innerHTML=`<h2>📊 สรุปยอดขายลงโต๊ะ</h2><p class="muted">วันขายเริ่ม 06:00 ถึงก่อน 06:00 ของวันถัดไป (เวลาไทย) • นับบิลที่ปิดและยืนยันชำระแล้วตามเวลาปิดบิล</p><div class="sales-toolbar"><label>วันขายเริ่มต้น<input type="date" data-field="from"></label><label>ถึงวันขาย<input type="date" data-field="to"></label><label>สาขา<select data-field="branch"><option value="">ทุกสาขา รวมโต๊ะเดิม</option></select></label><button data-action="load" style="background:#047857;color:white">แสดงรายงาน</button><button data-shortcut="today">วันนี้</button><button data-shortcut="yesterday">เมื่อวาน</button><button data-shortcut="week">7 วัน</button><button data-shortcut="month">เดือนนี้</button><button data-action="csv" disabled>ส่งออก CSV</button><button data-action="print" disabled>🖨 พิมพ์ A4</button><button data-action="pos80" disabled>🧾 พิมพ์ POS80</button><button data-action="line" disabled style="background:#06c755;color:#fff">ส่งเข้ากลุ่ม LINE</button><button data-action="copy" disabled>คัดลอกรายงาน</button></div><p class="muted">ปุ่มพิมพ์เปิดหน้าต่างเลือกเครื่องพิมพ์: เลือกกระดาษ A4 หรือเครื่อง POS80 ให้ตรงปุ่ม • ปุ่ม LINE ให้เลือกกลุ่มและยืนยันส่งเอง</p><p data-status role="status" aria-live="polite"></p><div data-results></div><div data-modal></div>`;
 const field=name=>body.querySelector('[data-field="'+name+'"]');const action=name=>body.querySelector('[data-action="'+name+'"]');
 const outputActions=['csv','print','pos80','line','copy'];
 const setOutputs=disabled=>outputActions.forEach(name=>{action(name).disabled=disabled;});
 const status=body.querySelector('[data-status]'),results=body.querySelector('[data-results]'),modal=body.querySelector('[data-modal]');let snapshot=null,generation=0;
 field('from').value=field('to').value=C.day();
 const ctx=getContext();if(ctx.lockedBranch){field('branch').disabled=true;field('branch').innerHTML=`<option value="${E(ctx.branchId||'')}">สาขาที่เข้าสู่ระบบ</option>`;}
 function branchName(id){return snapshot?.data.branches.find(b=>b.id===id)?.branch_name || 'โต๊ะเดิม/ไม่ระบุสาขา';}
 function card(label,value,note){return `<div class="sales-card">${E(label)}<strong>${E(value)}</strong><small>${E(note||'')}</small></div>`;}
 function table(headers,rows){return `<div class="scroll"><table><thead><tr>${headers.map(h=>`<th>${E(h)}</th>`).join('')}</tr></thead><tbody>${rows.length?rows.join(''):`<tr><td colspan="${headers.length}">ไม่มีรายการ</td></tr>`}</tbody></table></div>`;}
 function billRows(rows,showDetails=false){return rows.map(s=>`<tr><td class="reference">${E(s.ref)}</td><td>${E(s.tableName)}<br><small>${E(branchName(s.reportBranch))}</small></td><td>${E(time(s.closed_at))}${!s.closed_at?`<br><small>เปิด ${E(time(s.opened_at||s.created_at))}</small>`:''}</td><td>${E(methodName(s.method))}<br><small>${E(s.payment_status)}</small></td><td class="number">${money(s.gross)}</td><td class="number">${money(s.discount)}</td><td class="number">${money(s.net)}</td>${showDetails?`<td><button data-bill="${E(s.id)}">รายละเอียด</button></td>`:''}</tr>`);}
 function render(){
  const {model:m,range:r}=snapshot,t=m.totals;
  results.innerHTML=`<p class="muted">ช่วงเวลา ${E(time(r.start))} – ก่อน ${E(time(r.end))} • โหลดเมื่อ ${E(time(snapshot.loadedAt))}</p><div class="sales-cards">${card('ยอดขายรับชำระแล้ว',money(t.net),t.count+' บิลที่ปิดแล้ว')}${card('เงินสด',money(t.cash),'จากบิลที่ปิดในช่วงนี้')}${card('เงินโอน',money(t.transfer),'จากบิลที่ปิดในช่วงนี้')}${card('ส่วนลดท้ายบิล',money(t.discount),'ยอดก่อนลด '+money(t.gross))}${card('เฉลี่ยต่อบิล',money(t.count?Math.round(t.net/t.count):0),'ยอดสุทธิ ÷ จำนวนบิล')}${card('บิลเปิดยังไม่ชำระ',money(t.pending),t.pendingCount+' บิล • ทุกวันขาย')}${card('ชำระแล้วรอปิดโต๊ะ',money(t.paidOpen),t.paidOpenCount+' บิล • ยังไม่รวมยอดขายข้างบน')}${card('บัญชีลูกหนี้เครดิต','—','ยังไม่มีข้อมูลบัญชีลูกหนี้ในระบบ')}</div>
  ${m.undated.length?`<div class="warning">บิลเก่าไม่มีเวลาปิด ${m.undated.length} บิล รวม ${money(m.undated.reduce((n,s)=>n+s.net,0))} จึงยังไม่รวมยอดตามวันที่ เปิดดูรายการด้านล่างได้</div>`:''}
  ${m.unconfirmed.length?`<div class="warning">มีบิลปิดแล้วแต่ยังไม่ยืนยันชำระ ${m.unconfirmed.length} บิล ไม่รวมในยอดรับชำระแล้ว</div>`:''}
  ${t.other?`<div class="warning">ยอดรับชำระที่ไม่ระบุวิธี ${money(t.other)} รวมในยอดสุทธิแล้ว แต่ไม่จัดเป็นเงินสดหรือเงินโอน</div>`:''}
  <div class="sales-box"><h3>ยอดขายตามวันขาย</h3>${m.daily.map(d=>`<div class="chart-row"><span>${E(d.day)}</span><div><div class="bar" style="width:${Math.max(...m.daily.map(x=>x.net),1)>0?Math.max(0,d.net)/Math.max(...m.daily.map(x=>x.net),1)*100:0}%"></div></div><span class="number">${money(d.net)}</span></div>`).join('')}</div>
  <div class="two-cols"><div class="sales-box"><h3>สินค้าขายดี</h3><p class="muted">เรียงตามจำนวน • ยอดก่อนส่วนลดท้ายบิล • ตัดรายการปฏิเสธ/ยกเลิกออก</p>${table(['อาหาร','จำนวน','ยอดก่อนส่วนลด'],m.products.slice(0,30).map(p=>`<tr><td>${E(p.name)}</td><td class="number">${p.qty}</td><td class="number">${money(p.gross)}</td></tr>`))}</div><div class="sales-box"><h3>ส่วนลดแยกหมวด</h3>${table(['หมวดส่วนลด','จำนวนบิล','ส่วนลด'],m.discounts.map(d=>`<tr><td>${E(d.category)}</td><td>${d.count}</td><td class="number">${money(d.amount)}</td></tr>`))}</div></div>
  <div class="sales-box"><h3>บิลที่ปิดและรับชำระแล้ว</h3><input data-search placeholder="ค้นหาเลขบิล / ชื่อโต๊ะ" aria-label="ค้นหาบิล" style="width:100%;margin-bottom:10px"><div data-bill-table>${table(['เลขบิลอ้างอิง','โต๊ะ / สาขา','เวลาปิด','ชำระ','ก่อนลด','ส่วนลด','สุทธิ',''],billRows(m.bills,true))}</div></div>
  <div class="sales-box"><h3>บิลที่ยังต้องจัดการก่อนปิดวันขาย (${m.active.length})</h3><p class="muted">แสดงบิลเปิดค้างทุกวันขาย ไม่แปลงเป็นเครดิตและไม่ยกยอดแทนพนักงาน ต้องจัดการรับเงิน / ยกเลิก / ปิดเครดิตผ่านระบบที่รองรับให้ครบก่อนปิดวัน</p>${table(['เลขบิลอ้างอิง','โต๊ะ / สาขา','เวลาปิด / เวลาเปิด','สถานะชำระ','ก่อนลด','ส่วนลด','คงเหลือบิล'],billRows(m.active))}</div>
  <details class="sales-box"><summary>บิลเก่าที่ไม่มีเวลาปิด / ปิดแล้วแต่ยังไม่ยืนยันชำระ (${m.undated.length+m.unconfirmed.length})</summary><p class="muted">ไม่ใช้เวลาเปิดบิลแทนเวลารับเงิน จึงไม่รวมรายการเหล่านี้ในยอดขายตามวันที่</p>${table(['เลขบิลอ้างอิง','โต๊ะ / สาขา','เวลาปิด / เวลาเปิด','สถานะชำระ','ก่อนลด','ส่วนลด','ยอดบิล'],billRows([...m.undated,...m.unconfirmed]))}</details>
  <p class="muted">รายงานนี้เฉพาะลงโต๊ะ ไม่รวม Takeaway • ไม่รวมการรับชำระหนี้เก่า/คืนเงินที่ยังไม่มีข้อมูลบันทึก • เวลา 06:00 ใช้แบ่งวันขาย ไม่ได้ปิดบิลหรือปิดรอบให้อัตโนมัติ</p>`;
  results.querySelector('[data-search]').oninput=e=>{const text=e.target.value.trim().toLowerCase();results.querySelector('[data-bill-table]').innerHTML=table(['เลขบิลอ้างอิง','โต๊ะ / สาขา','เวลาปิด','ชำระ','ก่อนลด','ส่วนลด','สุทธิ',''],billRows(m.bills.filter(s=>(s.ref+' '+s.id+' '+s.tableName).toLowerCase().includes(text)),true));};
 }
 function showBill(id){const s=snapshot.model.bills.find(s=>s.id===id);if(!s)return;
  const groups=snapshot.model.detail.get(id)||[];
  modal.innerHTML=`<div class="sales-modal" role="dialog" aria-modal="true" aria-label="รายละเอียดบิล"><div><button data-close style="float:right">ปิด</button><h3>รายละเอียดบิล</h3><p class="reference">${E(s.ref)}</p><p>${E(s.tableName)} • ${E(branchName(s.reportBranch))}<br>ปิด ${E(time(s.closed_at))} • ${E(methodName(s.method))}</p>${groups.length?groups.map(o=>`<h4 class="reference">ออเดอร์ ${E(o.id)}</h4>${table(['รายการ','จำนวน','ยอดอาหาร'],o.rows.map(i=>`<tr style="${i.excluded?'text-decoration:line-through;color:#b91c1c':''}"><td>${E(i.name)}${i.option?'<br><small>'+E(i.option)+'</small>':''}${i.excluded?'<br>ยกเลิก/ปฏิเสธ':''}</td><td>${E(i.qty)}</td><td class="number">${money(i.amount)}</td></tr>`))}`).join(''):'<p>ไม่พบรายละเอียดอาหารของบิลนี้</p>'}<p>ยอดก่อนลด ${money(s.gross)}<br>ส่วนลด ${E(s.discount_category||'')} ${money(s.discount)}<br>${E(s.discount_note||'')}<br><strong>สุทธิ ${money(s.net)}</strong></p></div></div>`;
  const close=modal.querySelector('[data-close]');close.onclick=()=>{modal.innerHTML='';};close.focus();
 }
 results.addEventListener('click',e=>{const b=e.target.closest('[data-bill]');if(b)showBill(b.dataset.bill);});
 modal.addEventListener('keydown',e=>{if(e.key==='Escape')modal.innerHTML='';});
 async function refresh(){
  const version=++generation;let range;try{range=C.period(field('from').value,field('to').value);}catch(e){status.textContent=e.message;return;}
  const context=getContext();if(!context.vendorId||(context.lockedBranch&&!context.branchId)){status.textContent='กรุณาเปิดระบบพนักงานและรอข้อมูลสาขาก่อนดูรายงาน';return;}
  const chosen=context.lockedBranch?context.branchId:field('branch').value;
  snapshot=null;results.innerHTML='';modal.innerHTML='';setOutputs(true);status.style.color='#64748b';status.textContent='กำลังอ่านข้อมูลรายงาน…';
  try{
   const data=await loadData(context.client,context.vendorId,range);if(version!==generation)return;
   if(chosen&&!data.branches.some(b=>b.id===chosen))throw Error('ไม่พบสาขาที่เลือก กรุณาเข้าสู่ระบบหรือโหลดรายงานใหม่');
   const before=C.aggregate({...data,branchId:chosen});
   data.orders=await loadOrders(context.client,context.vendorId,before.bills.map(s=>s.id));
   if(version!==generation)return;
   const latest=getContext();if(latest.vendorId!==context.vendorId||(context.lockedBranch&&latest.branchId!==chosen))throw Error('ร้านหรือสาขาเปลี่ยน กรุณาโหลดรายงานใหม่');
   field('branch').innerHTML=(context.lockedBranch?'':'<option value="">ทุกสาขา รวมโต๊ะเดิม</option>')+data.branches.filter(b=>!context.lockedBranch||b.id===chosen).map(b=>`<option value="${E(b.id)}">${E(b.branch_name)}</option>`).join('');field('branch').value=chosen;
   snapshot={data,model:C.aggregate({...data,branchId:chosen}),range,loadedAt:new Date().toISOString(),branchLabel:chosen?(data.branches.find(b=>b.id===chosen)?.branch_name||chosen):'ทุกสาขา',store:context.storeName||'ร้านค้า'};
   render();status.textContent='โหลดครบแล้ว • รายงานอ่านข้อมูลอย่างเดียว';setOutputs(false);
  }catch(e){if(version!==generation)return;status.style.color='#b91c1c';status.textContent='โหลดรายงานไม่สำเร็จ: '+(e.message||e)+' — ไม่แสดงยอดศูนย์แทนข้อมูลที่โหลดไม่ได้';}
 }
 action('load').onclick=refresh;
 field('branch').onchange=refresh;
 for(const input of [field('from'),field('to')])input.onchange=()=>{generation++;snapshot=null;setOutputs(true);results.innerHTML='';status.textContent='กดแสดงรายงานเพื่อโหลดช่วงวันที่ใหม่';};
 for(const b of body.querySelectorAll('[data-shortcut]'))b.onclick=()=>{const today=C.day(),mode=b.dataset.shortcut;field('to').value=mode==='yesterday'?C.addDays(today,-1):today;field('from').value=mode==='week'?C.addDays(today,-6):mode==='month'?today.slice(0,7)+'01':field('to').value;refresh();};
 action('csv').onclick=()=>{if(!snapshot)return;const rows=[['วันขาย','เลขบิลอ้างอิง','โต๊ะ','สาขา','เวลาปิด (ไทย)','วิธีชำระ','ก่อนส่วนลด','ส่วนลด','สุทธิ','หมวดส่วนลด','หมายเหตุ']];for(const s of snapshot.model.bills)rows.push([C.day(s.closed_at),s.ref,s.tableName,branchName(s.reportBranch),time(s.closed_at),methodName(s.method),(s.gross/100).toFixed(2),(s.discount/100).toFixed(2),(s.net/100).toFixed(2),s.discount_category,s.discount_note]);const url=URL.createObjectURL(new Blob([C.csv(rows)],{type:'text/csv;charset=utf-8'}));const a=document.createElement('a');a.href=url;a.download='table-sales-'+snapshot.range.from+'_'+snapshot.range.to+'.csv';a.click();setTimeout(()=>URL.revokeObjectURL(url),1000);};
 function print(format){if(!snapshot)return;const win=window.open('','_blank','width=1000,height=800');if(!win)return alert('กรุณาอนุญาตเปิดหน้าต่างเพื่อพิมพ์รายงาน');win.document.write(reportDocument(snapshot,format));win.document.close();setTimeout(()=>{try{win.focus();win.print();}catch(e){status.textContent='เปิดรายงานแล้ว กรุณากด Ctrl+P ในหน้ารายงาน';}},300);}
 action('print').onclick=()=>print('a4');
 action('pos80').onclick=()=>print('pos80');
 action('line').onclick=()=>{if(!snapshot)return;const a=document.createElement('a');try{a.href=lineShareUrl(summaryText(snapshot,true));}catch(e){status.textContent=e.message;return;}a.target='_blank';a.rel='noopener noreferrer';a.click();status.textContent='กรุณาเลือกกลุ่มและยืนยันส่งในหน้า LINE อาจต้องเข้าสู่ระบบ LINE ก่อน — ระบบยังไม่ได้ยืนยันว่าข้อความส่งสำเร็จ';};
 action('copy').onclick=async()=>{if(!snapshot)return;const text=summaryText(snapshot);try{await navigator.clipboard.writeText(text);status.textContent='คัดลอกรายงานแล้ว เปิดกลุ่ม LINE แล้วกด Ctrl+V เพื่อวาง';}catch(e){modal.innerHTML='<div class="sales-modal" role="dialog" aria-modal="true" aria-label="คัดลอกรายงาน"><div><h3>คัดลอกรายงาน</h3><p>เลือกข้อความแล้วกด Ctrl+C จากนั้นวางในกลุ่ม LINE</p><textarea readonly style="width:100%;height:350px"></textarea><button data-close>ปิด</button></div></div>';const field=modal.querySelector('textarea');field.value=text;field.focus();field.select();modal.querySelector('[data-close]').onclick=()=>{modal.innerHTML='';};}};
 refresh();
 return{refresh};
}
root.NPXTableSales={mount,pages,loadData,loadOrders,summaryText,lineShareUrl,reportDocument};if(typeof module!=='undefined')module.exports=root.NPXTableSales;
})(typeof window!=='undefined'?window:globalThis);
