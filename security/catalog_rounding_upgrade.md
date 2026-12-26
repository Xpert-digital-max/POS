# Cashier fixes and two-level sales categories

Prepared for review; migration, catalog-admin deployment and this web release have NOT been applied.

## Requested behavior

- Cashier tables sort naturally (1, 2, 10; T1, T2, T10) without changing any table ID or branch/legacy filters.
- Percentage presets 10/15/20 only fill the cashier's discount draft; Save is still required.
- A discounted unpaid bill is collected at ceil(gross - discount), in whole baht. A separate rounding_adjustment preserves the stated discount and reconciles gross - discount + rounding = net. Example: 99 - 14.85 + 0.85 = 85.
- LINE reports use an initialized shareTargetPicker directly when available. Cashier browsers open the already configured dinein-share.html LIFF endpoint with a random draft key; text is kept in the new tab's private sessionStorage copy with a 10-minute expiry, never in the URL or on a public report server. The report preview requires an explicit user click. Ordinary customer shop sharing remains the existing Flex flow. Social Plugins are no longer used for reports.
- Existing categories stay the subcategories. main_categories is a separate catalog of main groups. The owner creates main groups and maps each existing category to one; menu IDs/category IDs/printer routes are retained. No inventory module is introduced.
- Reports open at main-category totals, drill into subcategories and then products. CSV, LINE and A4/POS80 use the selected scope, visibly identified. Bill CSV remains separate. Net amounts, including bill discounts and ceiling adjustments, are distributed using deterministic integer-cent largest-remainder allocation; totals are conserved exactly. Unknown/missing categories stay explicit and no revenue disappears. Grouping follows the current category mapping. Missing/inconsistent bill details are flagged.

## Database / access

Migration catalog_rounding_upgrade.sql adds the adjustment field, replaces the existing invoker calculator, and initializes only mutable unpaid discounted bills. Paid/closed and in-flight transfers are preserved. When a pending transfer is cancelled back to unpaid, its quote is recalculated with a revision bump; old checkout snapshots are rejected. Read-only preflight found zero mutable discounted bills needing repricing at preparation time; repeat this check immediately before deployment.

New main_categories has RLS: public catalog SELECT only for anon/authenticated, writes only via service_role. New parent assignment on categories is guarded against direct anonymous updates, and the composite FK prevents cross-vendor parent mapping. The FK is deferrable NO ACTION to retain vendor cascade-deletion behavior while preventing deletion of a parent with remaining children. No legacy table RLS policy is broadened.

catalog-admin verifies the existing opaque owner token via owner_get_vendor on the server and derives the vendor ID from that result. Client-supplied vendor IDs are ignored. It permits only validated main-category actions and CAS-protected subcategory assignment. Service credentials stay in Edge environment variables. verify_jwt=false is required because authentication is performed by the handler with the established owner session; no unauthenticated write path exists. No new SECURITY DEFINER function is added.

## Deployment after explicit approval

1. Recheck the current calculator definition and mutable discounted-bill impact. Stop/rebase if the reviewed baseline changed.
2. Apply the SQL migration atomically. Verify paid/closed amounts unchanged and run rollback-only smoke tests; no fixture remains.
3. Deploy catalog-admin using functions/catalog-admin/index.ts and handler.js, verify_jwt=false. Test unauthorized requests are denied without writes. Run database advisors.
4. Merge/deploy the reviewed PR. Verify served source and refresh the POS pages.
5. Owner: Menu -> main/subcategory manager -> create groups (or choose the four example groups) -> map existing subcategories. Reports -> reload -> choose main then subcategory. No names are guessed or existing categories moved automatically.

Tests: discount-db/upgrade.test.cjs runs the actual SQL in isolated PGlite, including ceiling, protected bills, cancelled-transfer resumption, revision guards, catalog RLS/assignment guard, same-vendor FK and vendor cascades. Additional tests cover owner API authorization/CAS, natural table sorting, preset drafts, allocation exactness, old categories, LIFF draft expiry/Unicode/cancellation, ordinary shop-share regression, category manager DOM and category-scoped report outputs. No actual LINE message or physical print was sent during tests. New stock functionality is explicitly deferred by the user.
