# แผนแก้ความปลอดภัย Supabase (FoodX-Delivery-POS)

## สิ่งที่ต้องทำทันที (ไม่ต้องแก้โค้ด)
1. **เปลี่ยน admin PIN** ที่ใช้กับฟังก์ชัน admin_* และ **เปลี่ยน API key ของ Thunder** (ตรวจสลิป) เพราะฟังก์ชันเหล่านี้เปิดให้ anon เรียกได้
2. **เปลี่ยน LINE channel access token** ถ้าเคยเก็บไว้ใน config.js, GAS หรือที่ใดที่เปิดอ่านได้
3. รัน `phase1_safe.sql` ใน Supabase SQL Editor (ปลอดภัย ไม่กระทบหน้าเว็บ มี rollback ในไฟล์)

## Phase 2 (ต้องแก้ SQL + HTML พร้อมกัน)
| เรื่อง | ปัญหา | วิธีแก้ |
|---|---|---|
| PIN พนักงาน | `staff-login.html`, `kitchen.html`, `restaurant-orders.html` ดึง `cashier_pin`/`kitchen_pin` ไปเทียบในเบราว์เซอร์ | สร้าง RPC `staff_verify_pin` ตรวจฝั่ง DB + จำกัดจำนวนครั้ง, เอาคอลัมน์ PIN ออกจากสิทธิ์ anon, แก้ `select('*')` ใน customer.html, customer_MOBILE_LIFF_FIXED.html |
| `set_branch_password` | anon เรียกได้โดยไม่ตรวจสิทธิ์ | ย้ายไป Edge Function ที่ตรวจเจ้าของร้าน |
| `admin_*` | PIN เดียว เดาได้ | ย้ายไป Edge Function + ล็อกจำนวนครั้ง + ถอน execute ของ anon |
| `orders` และตารางโต๊ะ | policy `true` แก้ได้ทุกแถว | ปิด UPDATE/INSERT ตรง ให้เขียนผ่าน RPC |
| wallet / topup | anon INSERT ได้ | ให้เขียนผ่าน Edge Function เท่านั้น |
| `influencers`, `*_withdrawals`, `vendors`, `menu_items`, `categories` | ไม่เปิด RLS | เปิด RLS หลังย้ายการเขียนไป RPC |
| ระยะยาว | ไม่มี Supabase Auth | ออก JWT จากการล็อกอิน LINE แล้วใช้ RLS ตาม JWT |
