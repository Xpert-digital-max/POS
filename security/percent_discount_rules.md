# Percentage-only exclusions and detailed category output

The owner can mark an individual product or an entire subcategory **ห้ามลด %**. Either restriction excludes that line from percentage discounts; enabling a product cannot override its restricted subcategory. Fixed-baht discounts remain available against the whole bill under the existing maximum-discount rules.

Example: eligible food 100 + percentage-exempt product 100. A 10% bill discount is 10, payable 190. A 20-baht discount is 20, payable 180. A 100% percentage discount leaves the exempt 100 payable. Existing ceiling rounding still applies after the final discount.

Owner controls:
- Menu product cards: **รายสินค้าห้ามลด % / รายสินค้าลด % ได้**.
- Main/subcategory management: **ห้ามลด % ทั้งหมวด / ลด % ได้ทั้งหมวด** beside each subcategory.
- If the subcategory restricts percentages, the product card also shows that effective restriction.
- Cashier bill preview shows the percentage-eligible and excluded amounts, and percentage bills print that basis.

The owner-session-validated `catalog-admin` endpoint calls an invoker RPC restricted to service_role. It checks the merchant and expected previous rule, locks active bills, saves the rule and reprices mutable unpaid bills in the same transaction. Public legacy catalog writes cannot alter the new rule. Rules are derived from current same-merchant menu/category records, not flags supplied in the customer's order JSON.

The calculator records its per-order-line eligibility and basis on the bill. The existing order trigger still adjusts gross; a subsequent eligibility refresh sees the final inserted/updated items. Rejections and removals therefore adjust both the eligible base and discount. Rule changes invalidate stale bill revisions. Paid, closed and transfer-verification snapshots remain unchanged. A cancelled transfer verification that returns to unpaid uses current rules. A deleted menu item retains its saved rule when its line identity still matches.

Category reports allocate percentage discounts only among eligible lines. Fixed-baht discounts retain allocation over all products. Saved eligibility is used for settled reports so future rule changes cannot move an old percentage discount onto a prohibited item. Gross, discount, rounding and net remain reconciled.

The same release adds a category picker to sales reports: select one or several main/subcategories or **เลือกทุกหมวด**, then use the picker’s A4, POS80, LINE, CSV or copy controls. Outputs group product quantities, gross and net by main/subcategory and show selected totals. Only categories with sales in the chosen branch/date range are listed. Existing drilldown is independent of this selection. LINE uses the existing explicit target picker and private draft; the existing message size limit still applies and an oversized selection is identified for narrowing or copying/printing.

Closing-day behavior is unchanged: choose a branch and one sales date. Closing the 26th does not advance the business date to the 27th. The cutoff is 06:00 Asia/Bangkok. Later bills in the same business day require another closing round; the confirmation now explains this.

Deployment after approval:
1. Apply `security/percent_discount_rules.sql` after the PR14 migrations.
2. Redeploy `functions/catalog-admin/index.ts` with the updated handler and the existing owner-session authentication (`verify_jwt=false`).
3. Merge/publish frontend and report files together. No historical paid bill is repriced.

Validation: Node core/API suites, DOM category/owner/cashier suites and PGlite migration fixtures test percentage-only restrictions, fixed-baht behavior, whole-category precedence, 100%, order additions/rejections, stale checkout, same-merchant ownership, compare-and-set rules, and unchanged paid/pending snapshots. Physical printer and actual LINE delivery remain user-side checks.
