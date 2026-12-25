# Table bill discounts

Prepared change; production migration has NOT been applied.

Cashier table bills support one bill-level discount: amount or percent, a category (โปรโมชั่น / สมาชิก / พนักงาน / อื่น ๆ), and a note. Save before printing or collecting money. This does not change already-paid takeaway orders.

`bill_amount` remains the payable net amount so existing customer payment, QR, and slip paths continue using the same amount. `gross_amount` stores the pre-discount amount. Existing historical rows are not rewritten; their gross amount is initialized on their next write. The two existing order functions keep their existing signatures and privilege modes, with only their amount accumulation redirected to the gross amount. New functions are SECURITY INVOKER and retain the current table/RLS access model.

Fixed discounts are capped at the remaining gross amount when food is cancelled. Percent discounts are recalculated when food changes. The originally entered discount_value is retained, so adding food can restore a fixed discount that was previously capped. Zero-net bills must be closed by staff; customers are directed to staff. Pending-transfer/review and paid/closed bills cannot have discounts changed. Checkout locks the session and compares the discount/amount revision; it does not fall back to old RPCs after a new RPC failure.

Deployment requires approval for the production migration and web release. Apply `security/table_bill_discounts.sql` atomically before merging/deploying the HTML. First verify existing two function bodies match the reviewed production definitions; stop and rebase the SQL if they have changed. If the schema is absent, the discount editor stays unavailable and the previous checkout path remains available.

Verification:

- `npm ci --prefix tests/discount-db --ignore-scripts` then `npm test --prefix tests/discount-db`: real PostgreSQL via isolated PGlite, fixtures only; legacy bills unchanged by migration; fixed/percent discounts, cancellation, addition, rounding, caps, stale changes, and settled bills.
- `node tests/discount-ui.cjs`: receipt totals and categories, excluded cancelled food, pending edits, settled states, and HTML escaping.
- Inline HTML JavaScript syntax checks for cashier and customer pages.

No physical printer or live customer payment was exercised. No production discount data has been written. Existing anon staff/RLS architecture is preserved, not replaced by a new authentication scheme. New invoker functions do not introduce SECURITY DEFINER privileges.
