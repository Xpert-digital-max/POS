# Table sales reports, historical bill reconciliation and closing rounds

The report shows whole baht, rounding each displayed currency upward. Stored amounts, paid receipts and receivable principal remain exact. Each section/export includes a display-only reconciliation difference because independently rounded rows can add up to more than the rounded grand total. This is not a ledger transaction or new revenue.

Owner: Dashboard → ยอดขายลงโต๊ะ. Cashier: Dashboard ยอดขายลงโต๊ะ in the cashier/table screen. The orange **ปิดวันขาย** button is above the report. Select one branch and one business date, then load and review the report. Business dates start at 06:00 Asia/Bangkok. The server refuses closing when older/current eligible bills remain open, unpaid or awaiting payment verification. Resolve each bill by payment in the existing checkout, named credit, cancellation with a reason, or empty-table closure. Credit requires debtor/contact/due date. Cancellation is retained as history and excluded from sales; empty tables are separate.

Closing records a branch/day round with its exact totals and bill IDs, and locks those bills against reopening or erasure. It does not stop selling: bills received later require another closing round. Repeating the same request ID returns the same round, and later rounds cannot include bills already assigned to a prior round. Nothing automatically marks unpaid bills as collected at 06:00.

The report has independent A4, POS80, LINE and CSV controls for daily totals, paid bills, credit bills, cancelled bills, empty tables, pending bills, undated bills, products, discounts, receivables, debt collections and closing history. Category controls appear both on the selected category panel and each main/subcategory row. POS80 section output uses vertical labelled entries. LINE retains the existing private report draft + LIFF target picker; the user selects the destination and confirms sending. No server-side group broadcast is added.

## Accounting treatment

- Paid sales, credit sales and actual money received are separate. Categories include paid plus credit sales with a separate credit column/total; debt collections are excluded from sales.
- Receivables link to the original bill. Collection records have independent timestamps, method and idempotency IDs; principal and the original sale never change when debt is collected. Debtor/contact corrections retain prior information in the private ledger.
- The owner-only **จัดประวัติบิลเก่า** workflow previews eligible old records across the entire merchant. Its repair request contains reviewed IDs, revisions, states and amounts. Any changed record aborts the whole batch. It excludes today's bills and payment-verification states.
- Old paid/cancelled records without a closing timestamp retain the unknown actual closing time. A separate reporting timestamp references their opening date and is labelled `legacy_open_date`. This does not assert when money was received.
- Old open zero-value tables with no orders close as empty. Old positive unpaid bills become closed credit with the original principal and an explicit unidentified-debtor placeholder only after confirmation. A zero-value bill with orders requires manual review. Actual close time for newly resolved old bills is the present time, with the separately labelled historical reporting date.
- No production records are changed by installing the migration. Historical reconciliation is a separate reviewed operation.

## Deployment

1. Review the SQL and release approval. Apply `security/table_sales_closing.sql` after the discount/catalog migrations.
2. Deploy `functions/sales-admin/index.ts` with JWT gateway verification disabled, matching the existing owner-session/custom staff workflow. Keep `SUPABASE_SERVICE_ROLE_KEY` only in Edge secrets. The handler verifies an opaque owner token or the branch's cashier PIN and derives merchant/branch identity on the server. CORS is limited to the existing Pages origin. Cashiers cannot run bulk historical repair.
3. Publish the frontend files together. The new ledger request is mandatory in the real report contexts; a ledger failure is an error, never an apparent zero balance.
4. Verify reads/auth boundaries and a non-writing report load. Run old-bill preview again just before any approved reconciliation. Verify the exact affected rows and ledger totals afterward.

New ledger/closing tables have RLS and no anonymous/authenticated grants. All mutation RPCs are SECURITY INVOKER, revoked from PUBLIC/anon/authenticated, and granted only to service_role. Existing checkout RPCs are retained. New report metadata is server managed; normal legacy checkout transitions receive an actual closing timestamp without changing their financial calculation.

## Fixture validation

- `node --test tests/*.cjs`
- `node tests/discount-ui.cjs`
- `npm test --prefix tests/discount-db` (PGlite applies the real migration SQL after the previous migrations)
- `npm test --prefix tests/table-sales-dom`

Tests cover historical provenance and rollback, stale snapshots, branch ownership, invalid/expired sessions, public permission denial, pending-bill closing blockers, immutable round snapshots, idempotent collection without duplicate sales, category conservation, whole-baht display, and independent print/LINE/CSV controls. Physical printing and an actual LINE message are user-side checks.
