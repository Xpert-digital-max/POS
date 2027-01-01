'use strict';
const {PGlite}=require('@electric-sql/pglite'),fs=require('node:fs'),path=require('node:path'),assert=require('node:assert/strict');
(async()=>{const db=new PGlite();await db.exec(`create role anon;create role authenticated;create role service_role bypassrls;
create table vendors(id text primary key);insert into vendors values('V'),('FOREIGN');
create table branches(id uuid primary key default gen_random_uuid(),merchant_id text,branch_name text);
create table restaurant_tables(id uuid primary key default gen_random_uuid(),branch_id uuid,table_name text);
create table categories(id uuid primary key default gen_random_uuid(),vendor_id text references vendors(id),name text);
create table table_sessions(id uuid primary key default gen_random_uuid(),vendor_id text,branch_id uuid,table_id uuid,session_status text default 'open',payment_status text default 'unpaid',payment_method text,bill_amount numeric default 0,opened_at timestamptz default now(),created_at timestamptz default now(),closed_at timestamptz,is_eod_closed boolean default false);
create table table_orders(id uuid primary key default gen_random_uuid(),vendor_id text,branch_id uuid,table_session_id uuid,table_id uuid,items jsonb,subtotal numeric,order_status text,created_at timestamptz);
create table table_service_requests(table_session_id uuid,status text);
grant usage on schema public to anon,authenticated,service_role;grant all on all tables in schema public to service_role;grant select,insert,update on table_sessions,table_orders,table_service_requests to anon;`);
for(const f of ['table_bill_discounts.sql','catalog_rounding_upgrade.sql','table_sales_closing.sql'])await db.exec(fs.readFileSync(path.join(__dirname,'../../security',f),'utf8'));
await db.exec(`create table menu_items(id uuid primary key default gen_random_uuid(),vendor_id text,category_id uuid,name text);grant select,insert,update,delete on menu_items to anon;grant all on menu_items to service_role;grant select,update on categories to anon;`);
await db.exec(fs.readFileSync(path.join(__dirname,'../../security/percent_discount_rules.sql'),'utf8'));
await db.exec('create trigger trg_sync_table_order_bill before update of items,order_status on table_orders for each row execute function sync_table_order_bill_on_update()');
await db.exec('alter table menu_items add column price numeric default 100;alter table menu_items add column is_available boolean default true;');
await db.exec(fs.readFileSync(path.join(__dirname,'../../security/daily_accounting.sql'),'utf8'));
await db.exec(fs.readFileSync(path.join(__dirname,'../../security/timed_services.sql'),'utf8'));

await db.exec(`alter table vendors add column name text;update vendors set name='Test shop';alter table restaurant_tables add column vendor_id text;
create table staff_print_requests(id uuid primary key default gen_random_uuid(),vendor_id text,branch_id uuid,table_id uuid not null,table_session_id uuid,member_id uuid,actor_name text,kind text check(kind in('table_qr','check_bill','order_ticket')),snapshot jsonb,request_id uuid unique,state text default 'queued',created_at timestamptz default now());grant all on staff_print_requests to service_role;`);
await db.exec(`alter table restaurant_tables add column is_active boolean default true;alter table table_service_requests add column table_id uuid;`);
await db.exec(fs.readFileSync(path.join(__dirname,'../../security/timed_service_quantity.sql'),'utf8'));
await db.exec(fs.readFileSync(path.join(__dirname,'../../security/timed_service_future_start.sql'),'utf8'));
await db.exec(fs.readFileSync(path.join(__dirname,'../../security/staff_table_operations.sql'),'utf8').split('CREATE FUNCTION public.staff_log(')[0]);
await db.exec(fs.readFileSync(path.join(__dirname,'../../security/service_reservations.sql'),'utf8'));
const branch=(await db.query("insert into branches(merchant_id,branch_name)values('V','สาขาหลัก')returning id")).rows[0].id;
const other=(await db.query("insert into branches(merchant_id,branch_name)values('FOREIGN','Other')returning id")).rows[0].id;
const table=(await db.query("insert into restaurant_tables(vendor_id,branch_id,table_name)values('V',$1,'BAR1')returning id",[branch])).rows[0].id;
const table2=(await db.query("insert into restaurant_tables(vendor_id,branch_id,table_name)values('V',$1,'BAR2')returning id",[branch])).rows[0].id;
const main=(await db.query("insert into main_categories(vendor_id,name,timed_service)values('V','Service',true)returning id")).rows[0].id;
const cat=(await db.query("insert into categories(vendor_id,name,main_category_id)values('V','Shrimp',$1)returning id",[main])).rows[0].id;
const item=(await db.query("insert into menu_items(vendor_id,name,category_id,price)values('V','Hourly',$1,120)returning id",[cat])).rows[0].id;
const future=(await db.query("select date_trunc('hour',now())+interval '2 days' stamp")).rows[0].stamp;
const due=(await db.query("select date_trunc('hour',now())+floor(extract(minute from now())/15)*interval '15 minutes' stamp")).rows[0].stamp;
const book=async(t=table,at=future,req=crypto.randomUUID(),rate=120)=>(await db.query("select pos_create_service_reservation('V',$1,$2,$3,$4,2,'Customer','Cashier',null,$5,$6) r",[branch,t,item,at,req,rate])).rows[0].r;
const req=crypto.randomUUID(),r=await book(table,future,req);assert.equal(r.state,'booked');assert.equal((await book(table,future,req)).id,r.id);assert.equal((await db.query('select count(*) n from table_sessions')).rows[0].n,0);assert.equal((await db.query('select count(*) n from table_service_timers')).rows[0].n,0);assert.equal((await db.query('select count(*) n from staff_print_requests')).rows[0].n,0);
await assert.rejects(()=>book(),/จองเวลาเดียวกัน/);await assert.rejects(()=>book(table2,future,crypto.randomUUID(),1),/ราคา/);await assert.rejects(()=>book(table2,new Date(Date.parse(future)+60000).toISOString()),/00/);
const list=(await db.query("select pos_list_service_reservations('V',$1,null) r",[branch])).rows[0].r;assert.equal(list.rows.length,1);assert.equal(list.rows[0].table_id,table);await assert.rejects(()=>db.query("select pos_list_service_reservations('V',$1,null)",[other]),/สาขา/);
const today=(await db.query("select ((now() at time zone 'Asia/Bangkok')-interval '6 hours')::date as business_day")).rows[0].business_day;
// Future-day bookings do not prevent today's close or generate sales today.
await db.query("insert into table_sales_closings(vendor_id,branch_id,business_day,actor,snapshot,request_id)values('V',$1,$2,'Cashier','{}',$3)",[branch,today,crypto.randomUUID()]);
await db.query('delete from table_sales_closings where branch_id=$1',[branch]); // fixture clock resumes same day
await db.query('update service_reservations set planned_start=$1 where id=$2',[due,r.id]);
await assert.rejects(()=>db.query("insert into table_sales_closings(vendor_id,branch_id,business_day,actor,snapshot,request_id)values('V',$1,$2,'Cashier','{}',$3)",[branch,today,crypto.randomUUID()]),/การจอง/);
// An occupied table must not receive another customer's timed charge.
const occupied=(await db.query("insert into table_sessions(vendor_id,branch_id,table_id)values('V',$1,$2)returning id",[branch,table])).rows[0].id;
await db.query('update menu_items set price=999 where id=$1',[item]);
await db.exec('set role service_role');let run=(await db.query('select pos_activate_due_reservations() r')).rows[0].r;await db.exec('reset role');
if(run.started!==1)console.error((await db.query('select last_error from service_reservations')).rows);
assert.equal(run.started,1);let active=(await db.query('select * from service_reservations where id=$1',[r.id])).rows[0];assert.notEqual(active.session_id,occupied);assert(active.timer_id);let timer=(await db.query('select * from table_service_timers where id=$1',[active.timer_id])).rows[0];assert.equal(new Date(timer.started_at).toISOString(),new Date(due).toISOString());assert.equal(Number(timer.hourly_rate),120);assert.equal(timer.quantity,2);assert.equal((await db.query('select running_timer_count from table_sessions where id=$1',[active.session_id])).rows[0].running_timer_count,1);assert.equal((await db.query('select count(*) n from staff_print_requests')).rows[0].n,1);assert.equal((await db.query('select pos_activate_due_reservations() r')).rows[0].r.started,0);assert.equal((await db.query('select count(*) n from staff_print_requests')).rows[0].n,1);
const stopped=(await db.query("select pos_stop_service_timer('V',$1,$2,$3,'Cashier') r",[branch,active.session_id,active.timer_id])).rows[0].r;assert.equal(Number(stopped.amount),240);assert.equal((await db.query('select order_id from table_service_timers where id=$1',[active.timer_id])).rows[0].order_id,stopped.order_id);
await db.query("update table_sessions set session_status='closed',payment_status='paid' where id=$1",[active.session_id]);await assert.rejects(()=>db.query("select pos_cancel_service_reservation('V',$1,$2,'Cashier','wrong')",[branch,r.id]),/ชำระ/);
await db.query('update menu_items set price=120 where id=$1',[item]);const cancel=await book(table2);await db.query("select pos_cancel_service_reservation('V',$1,$2,'Cashier','ไม่มา')",[branch,cancel.id]);assert.equal((await db.query('select state from service_reservations where id=$1',[cancel.id])).rows[0].state,'cancelled');
// Print failure rolls back bill/timer creation; a retry preserves the original start.
const retry=await book(table2);await db.query('update service_reservations set planned_start=$1 where id=$2',[due,retry.id]);await db.exec("create function fail_res_print()returns trigger language plpgsql as $$begin raise exception 'print unavailable';end$$;create trigger fail_res_print before insert on staff_print_requests for each row execute function fail_res_print();");const count=(await db.query('select count(*) n from table_sessions')).rows[0].n;assert.equal((await db.query('select pos_activate_due_reservations() r')).rows[0].r.failed,1);assert.equal((await db.query('select count(*) n from table_sessions')).rows[0].n,count);assert.equal((await db.query('select state from service_reservations where id=$1',[retry.id])).rows[0].state,'booked');await db.exec('drop trigger fail_res_print on staff_print_requests');await db.query('update service_reservations set next_attempt_at=now() where id=$1',[retry.id]);assert.equal((await db.query('select pos_activate_due_reservations() r')).rows[0].r.started,1);
// A worker delayed across a sales day requires explicit review, never silent old sales.
const missed=await book(table2,new Date(Date.parse(future)+86400000).toISOString());await db.query("update service_reservations set planned_start=$1::timestamptz-interval '2 days' where id=$2",[due,missed.id]);assert.equal((await db.query('select pos_activate_due_reservations() r')).rows[0].r.failed,1);assert.equal((await db.query('select state from service_reservations where id=$1',[missed.id])).rows[0].state,'needs_review');
await db.exec('set role anon');await assert.rejects(()=>db.query('select * from service_reservations'));await assert.rejects(()=>db.query('select pos_activate_due_reservations()'));await assert.rejects(()=>book());await db.exec('reset role');
await db.close();console.log('PASS reservations SQL: future booking without today sales, daily close guards, independent occupied-table bill, scheduled-time billing, booked price/quantity, exactly-once print, paid protection, cancellation, worker rollback/retry, missed-day review and private access.');
})().catch(e=>{console.error(e.message,e.where,e.query);process.exit(1)});
