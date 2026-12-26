# Daily sales less daily expenses

The accounting view has exactly three headline values: received dine-in sales (including net handwritten-sales adjustments), daily expenses, and remainder to remit. There are no opening balances, deposits, owner top-ups or wallet-transfer entries. Credit sales are separate from received sales. Existing old-debt collection reporting remains separate and is not counted as a new sale in this view. Non-daily business expenses belong in the user's separate overall accounts.

## Screens and entry workflow

Owner: **รายจ่ายรายวัน** tab opens the accounting panel inside the shared sales-report view. Cashier: **Dashboard ยอดขายลงโต๊ะ / รายจ่ายรายวัน**. Both have prominent **บันทึกรายจ่าย** and **บันทึกยอดขายย้อนหลัง** controls. Choose a branch first; cashier accounts are server-locked to their signed-in branch.

Daily expenses have business date, category, description, amount, cash/transfer method and optional reference/note. They can be amended with a reason and revision check, or voided with a reason. No physical deletion is provided. Changes retain previous values, actor and timestamp. Backdated additions affect the current report for their selected date without reopening old POS tables.

Daily reports include every active expense's description and amount, the received-sales total and the remainder. A4, POS80, LINE and CSV outputs use the same loaded snapshot. Amounts are exact internally and display in whole baht under the existing ceiling-display rule. Negative remainders are retained. The report identifies that this scope is dine-in POS plus handwritten adjustments, not all other sales channels.

## Handwritten historical category totals

Each row is a **net cash** sale adjustment for a branch/date/subcategory. It is not discounted again and does not invent a POS bill or product count.

- **additional**: only the amount not already recorded in POS, suitable for missing entries on an otherwise complete day.
- **daily_target**: the user's complete received category total including POS. The server uses the same paid-bill/category-allocation math as the frontend and stores only `entered total − paid POS category net`. Negative differences are rejected for review, never silently converted to an expense. Complete-day targets are also blocked when paid POS food detail or category assignment is incomplete, because that baseline cannot safely distinguish already-recorded sales. Explicitly reviewed additional-only entries remain possible. This mode is restricted to past business dates.
- Before saving, users click **ตรวจยอด POS** and review existing POS amount, adjustment and resulting total. The save endpoint recomputes POS category net itself and rejects a stale confirmation. Client-supplied baseline amounts and vendor IDs are ignored.
- A day/category with a complete-day target cannot also have separate active handwritten additions. Users must review/edit/void existing records before changing modes. This prevents mixing totals with additions and double counting.
- Optional quantity and unit refer only to the additional handwritten goods. The preview also shows POS quantity to help reconcile a complete-day count. Unknown quantities remain explicitly unknown. Category reports include the extra net sales under a labelled handwritten-summary row, rather than inventing individual sold products. Top-selling POS products remain based on actual item detail.
- Source total, POS baseline, adjustment, reference and edit history are retained. Paid POS bills, existing closing rounds and their original financial values are not rewritten.
- POS category assignment is based on current catalog mappings, matching existing reports. The stored target baseline is an as-of reference; recategorizing old products later can change category comparisons and requires review rather than automatic alteration of historical adjustments.

New POS closing rounds capture an `as-of` daily accounting snapshot in addition to their existing per-round sales snapshot. It contains all that day's received POS sales, handwritten adjustments, daily expenses and remainder, with entry IDs/revisions. Later amendments do not rewrite that snapshot; the live report shows latest values and entry history. Existing rounds predating this release stay unchanged. A new/edited/voided daily entry after the last closing allows a supplementary closing with zero new POS bills; unchanged days still refuse duplicate closing requests. No old table bill is reopened or attached to a second closing.

## Server and permissions

`table_daily_entries` has RLS and no PUBLIC/anon/authenticated grants. The two mutation RPCs are SECURITY INVOKER and executable only by service_role. `sales-admin` retains the existing server-verified owner session / cashier PIN identity, derives merchant/branch, and verifies branch ownership. Cashier-supplied branch/vendor/actor fields cannot expand their scope. Create request IDs prevent replay from creating duplicate entries; updates and voids use revision checks.

The Edge function bundles copies of `table-sales-core.js` and `sales-category-core.js` as `report-core.js` and `category-core.js`. Keep them byte-identical when changing either shared reporting core; a fixture test enforces this. They are used to derive the paid POS category baseline server-side, including percentage exemptions and discount/rounding allocation.

## Deployment after approval

1. Apply `security/daily_accounting.sql` after PR14 and PR15 migrations. It creates private daily records and a new-closing snapshot trigger; it does not enter any actual expenses or handwritten totals.
2. Redeploy `functions/sales-admin/index.ts` with `handler.js`, `report-core.js` and `category-core.js`, retaining its existing handler authentication (`verify_jwt=false`).
3. Merge all frontend files, including `daily-accounting-core.js`, together. Report loads fail visibly if their accounting data cannot be read.
4. Verify anonymous denial and private table/RPC permissions. Actual historic amounts are entered by the user through preview/confirmation; no financial figures are guessed.

Validation: Node aggregation/API fixtures, PGlite actual SQL fixtures, DOM expense create/edit/void and manual-target preview/save tests, existing checkout/discount/closing regression suites, and long receipt printing tests. Physical printer cutting is still controlled by printer/driver configuration as described in `printing/README-TH.md`.
