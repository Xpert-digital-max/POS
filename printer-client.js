(function (root) {
    'use strict';
    const cancelled = item => ['rejected','cancelled','canceled'].includes(String(item.status || '').toLowerCase());
    const key = (vendor, branch) => 'npx_printers_v1:' + vendor + ':' + (branch || 'main');
    const defaults = () => ({ enabled:false, ip:'', port:9100, usb:'', width:576, fallback:'kitchen', routes:{} });
    function load(vendor, branch) {
        try { return { ...defaults(), ...JSON.parse(localStorage.getItem(key(vendor,branch)) || '{}') }; }
        catch (_) { return defaults(); }
    }
    function token() { return localStorage.getItem('npx_print_pairing_token') || ''; }
    function privateIP(ip) {
        const a = String(ip).split('.');
        if (a.length !== 4 || a.some(x => !/^\d{1,3}$/.test(x) || Number(x)>255)) return false;
        const n = a.map(Number);
        return n[0] === 10 || (n[0] === 192 && n[1] === 168) || (n[0] === 172 && n[1]>=16 && n[1]<=31);
    }
    async function bridge(path, body) {
        if (!token()) throw new Error('ยังไม่ได้จับคู่ NPX Print Bridge ในหน้าตั้งค่าเครื่องพิมพ์');
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), 120000);
        try {
            const response = await fetch('http://127.0.0.1:17849' + path, {
                method:body ? 'POST' : 'GET', headers:{ 'X-NPX-Token':token(), ...(body ? {'Content-Type':'application/json'} : {}) },
                body:body ? JSON.stringify(body) : undefined, signal:controller.signal,
                targetAddressSpace:'loopback'
            });
            const result = await response.json();
            if (!response.ok) throw new Error(result.error || 'เชื่อมต่อเครื่องพิมพ์ไม่สำเร็จ');
            return result;
        } catch (err) {
            if (err instanceof TypeError || err.name === 'AbortError') throw new Error('ติดต่อ NPX Print Bridge ไม่ได้ กรุณาเปิดตัวช่วยบนคอม Windows และอนุญาต Local network ใน Chrome');
            throw err;
        } finally { clearTimeout(timer); }
    }
    function split(items, settings, menuCategory) {
        const groups = {kitchen:[],cashier:[]};
        for (const item of items) {
            if (cancelled(item)) continue;
            const cat = item.category_id || menuCategory[String(item.id)] || '';
            const route = settings.routes[String(cat)] || settings.fallback;
            if (!groups[route]) throw new Error('ยังไม่ได้กำหนดเครื่องพิมพ์ของหมวดนี้');
            groups[route].push(item);
        }
        return groups;
    }
    function imageFor(order, items, station, width, isCancel) {
        // Draw Thai text as an image so raw LAN printing does not depend on a printer code page.
        const canvas = document.createElement('canvas'); canvas.width = width;
        const ctx = canvas.getContext('2d');
        const lines = [];
        function wrap(text, size, bold) {
            ctx.font = (bold ? 'bold ' : '') + size + 'px Tahoma, sans-serif';
            let line='';
            for (const ch of String(text || '')) {
                if (ch === '\n' || ctx.measureText(line+ch).width>width-40) {
                    lines.push({text:line,size,bold}); line=ch==='\n'?'':ch;
                } else line+=ch;
            }
            lines.push({text:line,size,bold});
        }
        wrap(isCancel ? 'ยกเลิกออเดอร์' : order.service_start_notice?(order.service_scheduled_notice?'ใบนัดเริ่มบริการรายชั่วโมง':'ใบเริ่มบริการรายชั่วโมง'): (station==='kitchen'?'ใบสั่งอาหาร • ครัว':'ใบสั่งเครื่องดื่ม • แคชเชียร์'),30,true);
        wrap(order.displayTitle || 'ออเดอร์',34,true);
        wrap(order.branchName || '',22,false);
        wrap('เลขออเดอร์: '+(order.order_number || order.reference_no || order.shortRef || order.id || '-'),28,true);
        wrap(new Date(order.created_at || Date.now()).toLocaleString('th-TH'),20,false);
        wrap('--------------------------------',22,false);
        for (const item of items) {
            wrap(item.qty+' x '+item.name,38,true);
            if (item.option) wrap('ตัวเลือก: '+item.option,28,false);
            if (item.note) wrap('หมายเหตุ: '+item.note,30,true);
            wrap('',12,false);
        }
        if(order.service_start_notice){wrap(order.service_scheduled_notice?'รอเริ่มตามเวลาที่กำหนด • ยังไม่คิดค่าบริการ':'บันทึกเริ่มแล้ว • ยังไม่ใช่ใบรับชำระเงิน',22,true);if(order.requested_by)wrap('ผู้บันทึก: '+order.requested_by,22,false);}
        wrap('---------- จบรายการ ----------',20,false);
        const height = 40 + lines.reduce((sum,l)=>sum+l.size+12,0);
        if (height>12000) throw new Error('บิลยาวเกินไป กรุณาแบ่งออเดอร์ก่อนพิมพ์');
        canvas.height=height;ctx.fillStyle='#fff';ctx.fillRect(0,0,width,height);ctx.fillStyle='#000';
        let y=25;
        for (const l of lines) { ctx.font=(l.bold?'bold ':'')+l.size+'px Tahoma, sans-serif';ctx.textBaseline='top';ctx.fillText(l.text,20,y);y+=l.size+12; }
        return canvas.toDataURL('image/png').split(',')[1];
    }
    async function printOrder(order, context, options={}) {
        const settings=load(context.vendorId,context.branchId);
        if (!settings.enabled) throw new Error('ยังไม่ได้เปิดการพิมพ์ตรง LAN/USB ในหน้าตั้งค่า');
        let items=typeof order.items==='string'?JSON.parse(order.items):order.items;
        if (!Array.isArray(items)) items=Object.values(items || {});
        const ids=[...new Set(items.filter(i=>!i.category_id && i.id).map(i=>String(i.id)))];
        const categoryMap={};
        if (ids.length) {
            const {data,error}=await context.client.from('menu_items').select('id,category_id').eq('vendor_id',context.vendorId).in('id',ids);
            if (error) throw new Error('โหลดหมวดเครื่องพิมพ์ไม่ได้: '+error.message);
            (data||[]).forEach(m=>{categoryMap[String(m.id)]=m.category_id;});
        }
        const groups=split(items,settings,categoryMap);
        const jobs=[];
        for (const station of ['kitchen','cashier']) {
            if (!groups[station].length) continue;
            if (station==='kitchen' && !privateIP(settings.ip)) throw new Error('กรุณากรอก IP เครื่องครัว เช่น 192.168.1.100');
            if (station==='cashier' && !settings.usb.trim()) throw new Error('กรุณาเลือกชื่อเครื่อง USB จาก Windows');
            const destination=station==='kitchen'?{type:'lan',ip:settings.ip,port:settings.port}:{type:'usb',name:settings.usb};
            const jobId=[context.vendorId,context.branchId||'main',order.id,options.isCancel?'cancel':'new',station,options.manual?crypto.randomUUID():'auto'].join(':');
            jobs.push({jobId,destination,image:imageFor(order,groups[station],station,settings.width,options.isCancel)});
        }
        if (!jobs.length) return {status:'skipped'};
        // The bridge accepts the whole batch only after validating every destination.
        return bridge('/print',{jobs});
    }
    function mountSettings(host, getContext) {
        if (!host) return;
        host.innerHTML='<h3>🖨 เครื่องพิมพ์ครัว / แคชเชียร์</h3><p>ตั้งค่าบน Chrome ของคอม Windows ที่รับออเดอร์ ค่านี้เก็บเฉพาะคอมและเบราว์เซอร์นี้ แยกตามร้านและสาขา</p>';
        const body=document.createElement('div');host.appendChild(body);
        const style=document.createElement('style');style.textContent='.npx-printers label{display:block;margin:12px 0 4px}.npx-printers input:not([type=checkbox]),.npx-printers select{box-sizing:border-box;padding:9px;max-width:100%;width:100%;border:1px solid #ccc;border-radius:6px}.npx-printers button{padding:10px;margin:5px 5px 0 0;cursor:pointer}.npx-printers table{width:100%;border-collapse:collapse}.npx-printers td{padding:5px}.npx-printers small{display:block;color:#666}';host.appendChild(style);host.classList.add('npx-printers');
        const branchSelect=document.createElement('select');host.insertBefore(branchSelect,body);
        const status=document.createElement('p');status.setAttribute('role','status');host.appendChild(status);
        let context;
        let renderVersion=0;
        let branchNames=new Map();
        function savedProfiles(vendor){
            const prefix='npx_printers_v1:'+vendor+':',found=[];
            for(let i=0;i<localStorage.length;i++){
                const name=localStorage.key(i);if(!name?.startsWith(prefix))continue;
                try{const value=JSON.parse(localStorage.getItem(name));if(!value||typeof value!=='object'||Array.isArray(value))continue;
                    if(!value.usb&&!value.ip&&!Object.keys(value.routes||{}).length)continue;
                    const branch=name.slice(prefix.length);found.push({branch,value});
                }catch(_){}
            }
            return found;
        }
        const message=(text,error=false)=>{status.textContent=text;status.style.color=error?'#b71c1c':'#137333';};
        const field=(parent,label,type,value)=>{const l=document.createElement('label');l.textContent=label;parent.appendChild(l);const e=document.createElement('input');e.type=type;e.value=value;parent.appendChild(e);return e;};
        function button(text,action){const b=document.createElement('button');b.type='button';b.textContent=text;b.onclick=async()=>{b.disabled=true;try{await action()}catch(e){message(e.message,true)}finally{b.disabled=false}};body.appendChild(b);return b;}
        async function render(recovered=null) {
            const version=++renderVersion;
            const context=getContext();if (!context.vendorId) {message('กรุณารอข้อมูลร้านแล้วกดโหลดตั้งค่าอีกครั้ง',true);return;}
            const branch=branchSelect.value;const s=recovered?{...defaults(),...recovered}:load(context.vendorId,branch);body.innerHTML='';
            const recoveryNote=document.createElement('p');recoveryNote.textContent=recovered?'โหลดค่าที่เคยบันทึกมาให้ตรวจแล้ว ยังไม่บันทึกทับสาขานี้':'สาขาที่กำลังตั้งค่า: '+(branchNames.get(branch)||'สาขาหลัก');body.appendChild(recoveryNote);
            button('🔎 ค้นหาค่าที่เคยบันทึกในคอมนี้',()=>{
                const profiles=savedProfiles(context.vendorId);let panel=body.querySelector('[data-printer-recovery]');if(panel)panel.remove();panel=document.createElement('div');panel.dataset.printerRecovery='true';body.insertBefore(panel,recoveryNote.nextSibling);
                const note=document.createElement('p');note.textContent=profiles.length?'พบ '+profiles.length+' ชุดของร้านนี้ เลือกโหลดเพื่อตรวจค่าเดิมก่อนบันทึก ค่าต้นฉบับจะยังอยู่':'ไม่พบค่าที่เคยบันทึกของร้านนี้ในพื้นที่เก็บข้อมูล Chrome ที่กำลังเปิดอยู่ จึงยังคืนค่าอัตโนมัติไม่ได้';panel.appendChild(note);
                for(const profile of profiles){const b=document.createElement('button');b.type='button';b.textContent='โหลด '+(branchNames.get(profile.branch)||(profile.branch==='main'?'สาขาหลัก (ค่าเดิม)':'สาขาเดิม '+profile.branch))+' • USB '+(profile.value.usb||'ไม่ได้ตั้ง')+' • LAN '+(profile.value.ip||'ไม่ได้ตั้ง')+' • '+Object.keys(profile.value.routes||{}).length+' หมวด';b.onclick=()=>render(profile.value).catch(e=>message(e.message,true));panel.appendChild(b);}
            });
            const enabled=field(body,'เปิดการพิมพ์ตรงผ่าน NPX Print Bridge','checkbox','');enabled.checked=s.enabled;
            const pair=field(body,'รหัสจับคู่ (จากหน้าต่าง START-PRINT-BRIDGE.cmd)','password',token());
            const ip=field(body,'IP เครื่องครัว POS80 (LAN)','text',s.ip);ip.placeholder='เช่น 192.168.1.100';
            const port=field(body,'พอร์ต LAN','number',s.port);port.min='1';port.max='65535';
            const usb=field(body,'ชื่อเครื่อง POS80 USB ใน Windows','text',s.usb);
            const list=document.createElement('datalist');list.id='npx-usb-printers-'+Math.random().toString(16).slice(2);usb.setAttribute('list',list.id);body.appendChild(list);
            const width=field(body,'ความกว้างพิมพ์ (จุด): POS80 ทั่วไปใช้ 576','number',s.width);
            const routeSelect=value=>{const e=document.createElement('select');for(const [v,t] of [['kitchen','ครัว • LAN'],['cashier','แคชเชียร์ • USB']]){const o=document.createElement('option');o.value=v;o.textContent=t;e.appendChild(o)}e.value=value;return e;};
            const fallbackLabel=document.createElement('label');fallbackLabel.textContent='เมนูที่ไม่มีหมวด / ไม่ได้กำหนด';body.appendChild(fallbackLabel);const fallback=routeSelect(s.fallback);body.appendChild(fallback);
            const {data:cats,error}=await context.client.from('categories').select('id,name').eq('vendor_id',context.vendorId);
            if(version!==renderVersion)return;
            if (error) throw error;
            const routes={};const table=document.createElement('table');body.appendChild(table);
            for(const cat of cats||[]){const tr=document.createElement('tr');const td=document.createElement('td');td.textContent=cat.name;tr.appendChild(td);const target=document.createElement('td');const sel=routeSelect(s.routes[cat.id]||s.fallback);routes[cat.id]=sel;target.appendChild(sel);tr.appendChild(target);table.appendChild(tr);}
            function save(){if(enabled.checked && !pair.value.trim())throw new Error('กรุณากรอกรหัสจับคู่');if(ip.value && !privateIP(ip.value.trim()))throw new Error('IP เครื่องครัวต้องเป็น IP ภายในร้าน');if(![512,576].includes(Number(width.value)))throw new Error('ความกว้างต้องเป็น 512 หรือ 576');if(!Number.isInteger(Number(port.value))||Number(port.value)<1||Number(port.value)>65535)throw new Error('พอร์ตไม่ถูกต้อง');const value={enabled:enabled.checked,ip:ip.value.trim(),port:Number(port.value),usb:usb.value.trim(),width:Number(width.value),fallback:fallback.value,routes:{...(s.routes||{}),...Object.fromEntries(Object.entries(routes).map(([id,e])=>[id,e.value]))}};localStorage.setItem(key(context.vendorId,branch),JSON.stringify(value));localStorage.setItem('npx_print_pairing_token',pair.value.trim());return value;}
            button('💾 บันทึกเครื่องพิมพ์',()=>{save();if(root.dispatchEvent && typeof CustomEvent!=='undefined')root.dispatchEvent(new CustomEvent('npx-printer-settings-saved',{detail:{vendorId:context.vendorId,branchId:branch}}));message('บันทึกแล้ว เปิดหน้ารับออเดอร์ด้วย Chrome บนคอมนี้ และเปิดพิมพ์อัตโนมัติเฉพาะคอมหลัก')});
            button('🔌 เชื่อมต่อ / โหลดชื่อเครื่อง USB',async()=>{save();const data=await bridge('/printers');list.innerHTML='';for(const name of data.printers){const o=document.createElement('option');o.value=name;list.appendChild(o);}message('เชื่อมต่อแล้ว พบ '+data.printers.length+' เครื่อง คลิกช่องชื่อ USB เพื่อเลือก');});
            for(const station of ['kitchen','cashier'])button('ทดสอบ '+(station==='kitchen'?'ครัว LAN':'USB'),async()=>{const current=save();if(!current.enabled)throw new Error('เปิดการพิมพ์ตรงก่อนทดสอบ');if(station==='kitchen'&&!privateIP(current.ip))throw new Error('กรอก IP เครื่องครัวก่อน');if(station==='cashier'&&!current.usb)throw new Error('เลือกเครื่อง USB ก่อน');await bridge('/print',{jobs:[{jobId:'test:'+crypto.randomUUID(),destination:station==='kitchen'?{type:'lan',ip:current.ip,port:current.port}:{type:'usb',name:current.usb},image:imageFor({displayTitle:'ทดสอบเครื่องพิมพ์ POS80',id:'TEST'},[{name:'ทดสอบภาษาไทย',qty:1}],station,current.width,false)}]});message('ส่งบิลทดสอบแล้ว กรุณาตรวจที่เครื่องจริง');});
            const help=document.createElement('p');help.textContent='หา IP: พิมพ์ Self-test/Network configuration ของเครื่องครัวตามคู่มือรุ่นเครื่อง แล้วกรอกเลข IPv4 ไม่ใช่ IP ของคอม หากบิลไม่ออกให้ตรวจสาย กระดาษ และพอร์ต 9100';body.appendChild(help);
        }
        async function init(){try{context=getContext();if(!context.vendorId){setTimeout(init,1000);return;}const {data,error}=await context.client.from('branches').select('id,branch_name').eq('merchant_id',context.vendorId);if(error)throw error;const latest=getContext();if(latest.vendorId!==context.vendorId){await init();return;}context=latest;branchNames=new Map((data||[]).map(b=>[b.id,b.branch_name]));branchSelect.innerHTML='';for(const b of data||[]){const o=document.createElement('option');o.value=b.id;o.textContent=b.branch_name;branchSelect.appendChild(o);}if(!branchSelect.options.length){const o=document.createElement('option');o.value='';o.textContent='สาขาหลัก';branchSelect.appendChild(o);}const preferred=context.branchId||(data||[]).find(b=>b.branch_name==='สาขาหลัก')?.id;if(preferred&&Array.from(branchSelect.options).some(o=>o.value===preferred))branchSelect.value=preferred;branchSelect.onchange=()=>render().catch(e=>message(e.message,true));await render();}catch(e){message(e.message,true)}}
        if(root.addEventListener)root.addEventListener('npx-printer-context',event=>{
            const detail=event.detail || {};const current=getContext();
            if(detail.vendorId!==current.vendorId || branchSelect.value===detail.branchId)return;
            if(!Array.from(branchSelect.options).some(o=>o.value===detail.branchId))return;
            branchSelect.value=detail.branchId;
            render().catch(e=>message(e.message,true));
        });
        init();
    }
    async function printDocument(id,image,context){
        const settings=load(context.vendorId,context.branchId);
        if(!settings.enabled)throw new Error('เปิดการพิมพ์ตรงก่อน');
        const destination=settings.usb?.trim()?{type:'usb',name:settings.usb}:privateIP(settings.ip)?{type:'lan',ip:settings.ip,port:settings.port}:null;
        if(!destination)throw new Error('เลือกเครื่องพิมพ์ USB หรือกรอก IP ก่อน');
        return bridge('/print',{jobs:[{jobId:'staff_print:'+id,destination,image}]});
    }
    root.NPXPrinting={load,split,privateIP,printOrder,mountSettings,printDocument};
    if(typeof module!=='undefined')module.exports=root.NPXPrinting;
})(typeof window!=='undefined'?window:globalThis);
