# Hourly table services

This adds an opt-in hourly-service mode to main categories. Existing normal menu items, orders and historical bills are not converted. Do not replace manually entered fees with new timers without reviewing the bill for duplicate service periods.

## Deployment

After release approval:

1. Apply `security/timed_services.sql` once, after the existing discount, category, percent-rule, closing and daily-accounting migrations.
2. Redeploy `sales-admin` with its existing report/category bundles and updated handler. Redeploy `catalog-admin` with its updated handler. Preserve existing custom body authentication and JWT configuration.
3. Publish the frontend files. The cashier loads `timed-services.js?v=17`; owner catalog loads the updated catalog manager.
4. Keep category mode disabled until the owner checks the hourly menu prices and assigns the correct subcategories. No category is enabled automatically by the migration.

## Owner setup

In the owner menu management page, open “จัดหมวดหลักให้หมวดย่อย / สรุปรายงาน”. Click “สินค้าปกติ” beside the intended main category and confirm hourly mode. All products within its subcategories then require the staff timer workflow. Keep food/drink items in normal categories. Set each service product's price to its one-hour rate. Different service products can have different rates.

Turning hourly mode off stops new starts for those products; already running timers remain visible and use their captured rate until stopped/cancelled. The normal percentage-discount permissions remain in force; fixed-baht discounts still work across the bill.

## Cashier workflow

Open a table, then use “บริการจับเวลารายชั่วโมง” above the bill:

1. Select the service. Enter the starting date and time in Thailand time; the default is the current time. Add an optional person/rod label to distinguish simultaneous services on one table.
2. Click “เริ่มบันทึกเวลา” and confirm. Start time and hourly rate are saved on the server and survive refresh/closing the page. Entered time must be no later than server time and no earlier than 06:00 of the bill's opening business day.
3. When the service ends, click “หยุดและลงบิล” before printing/checking out. The server calculates elapsed whole seconds, rounds up to whole hours (minimum one hour), and inserts exactly one served service charge. Example: 1 hour 10 minutes at 120 baht/hour = 2 hours, 240 baht.
4. A service charge does not enter the kitchen print queue. It appears in the customer's normal bill and category sales reports after payment.

Running timers show estimates only. The final stop time is the time the server receives the stop request. The database prevents checkout, credit closure and table cancellation while timers remain running, including old clients. A failed/uncertain request must be checked with “โหลดรายการล่าสุด” before retrying; the start request ID and stop operation are idempotent.

Use the timer panel's cancellation button with a reason to cancel a running timer without a fee, or reverse a stopped charge while the bill is still unpaid. The original timer, stop and cancellation audit remain. Normal food-row deletion is not available for timer charges. Paid/closed bills cannot be changed through this panel.

## Access and consistency

The timer ledger has RLS and no anonymous/authenticated grants. Only service-role invoker RPCs can access/mutate it after the edge handler verifies the owner session or cashier branch PIN. Merchant, branch, actor, rate and billing hours are server-derived. Session locking serializes starts/stops/checkout; protected running counters prevent stale-client closure. A deferred unique order link and insert guard bind each stopped timer to one exact fee, and prevent QR customers from ordering hourly products as ordinary quantities. Existing subscription and bill-discount triggers still apply.

## Verification

- `node --test tests/*.cjs`
- `npm test --prefix tests/discount-db`
- `npm test --prefix tests/table-sales-dom`

Covers hour boundaries, entered Bangkok time, start/stop replay, saved rate, removed-menu percentage exemption, branch isolation, private RPC access, checkout blocking, fee cancellation, ordinary food and discounts, persistent UI state and escaped timer labels. Real printer hardware and production checkout are not exercised by these local tests.
