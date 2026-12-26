# Dine-in sales dashboard

Read-only report added to the owner dashboard (all branches or one branch) and the authenticated cashier screen (current branch only). No schema, order, payment, printer, or table-board behavior is changed by this feature.

A business date runs from 06:00 Asia/Bangkok to before 06:00 the next calendar day. Date ranges are inclusive business dates and exclusive timestamps, limited to 93 days. Paid states recognized in the existing data: paid, verified, paid_cash, paid_transfer. Totals use closed_at and exclude cancelled/rejected food. Discount amounts are counted once at bill level. Product ranking uses pre-bill-discount item amounts and labels that basis explicitly.

Legacy tables/sessions without branch IDs belong to the main branch, using the existing main-branch convention. Closed bills without closed_at are shown separately and never assigned to an invented payment date. Closed-but-unconfirmed bills are excluded from collected-sales totals. Open bills across all dates are shown separately, distinguishing unpaid from verified/paid-but-not-closed. There is no receivables ledger in the current schema; the report does not invent credit entries, roll over or close bills, or offer an end-of-day closing button. Implement the separately agreed receivables/closing workflow before enabling day closing.

Bills and product details can be inspected. CSV exports dated paid bill rows with formula-injection escaping. A4 printing summarizes the same loaded snapshot. All paginated reads are vendor scoped, branches use merchant_id, old NULL-branch tables remain included, and any failed page fails the report rather than showing a false zero. Reports never bypass the existing owner/cashier guards or add database privileges.

Checks:

- node --test tests/table-sales.cjs tests/automatic-print.cjs tests/printer-settings.cjs tests/printer-bridge.cjs
- node tests/discount-ui.cjs
- npm ci --prefix tests/table-sales-dom --ignore-scripts && npm test --prefix tests/table-sales-dom
- Inline script syntax checks for both integrated HTML pages.
- Read-only production query as anon confirmed access to the existing reporting fields and the presence of undated closed bills. No customer/order/bill data was changed for report tests.

DOM tests use fixtures; physical printing and a logged-in visual browser session were not exercised. The attempted browser download was unavailable; actual DOM rendering and interactions were checked with jsdom instead.

## LINE group sharing and A4 / POS80 output

Explicit buttons create A4 landscape detail output or a compact 80 mm report from the same loaded snapshot. POS80 uses the browser's print dialog and Windows printer driver; select the POS80 printer and 80 mm paper. No automatic kitchen job or Print Bridge state is changed.

The LINE button uses LINE Social Plugins' documented custom Share link. It opens LINE recipient selection; the user chooses the group and confirms. This is sharing from the user's LINE account, not a bot/OA push to a stored group. Only a fixed public dashboard URL is shared alongside the compact summary, never the current URL's vendor ID, PIN, token, or query parameters. No message is sent by the application tests and opening the chooser is not treated as delivery confirmation. The provider may ask the user to log in. A copy button provides full summary text with a manual-copy fallback. Overlong Share URLs are rejected with a copy instruction instead of silently truncating totals.

Primary reference: https://developers.line.biz/en/docs/line-social-plugins/install-guide/using-line-share-buttons/ (custom icons / URL and text sharing). This documented web sharing flow is used instead of mobile-only LINE URL schemes on Windows.

Additional regression checks cover matching A4/POS80 amounts, thermal paper sizing, escaped labels, safe LINE URL encoding, long-URL handling, output button interactions, clipboard fallback, and disabling all outputs on an incomplete report. No physical A4/POS80 output or actual LINE group delivery was exercised by the agent.


Current upgrade replaces the Social Plugins link with LIFF Target Picker and a private cashier draft bridge (report-share.js + dinein-share.html). Main/subcategory drilldown and selected-scope LINE/print/CSV are described in catalog_rounding_upgrade.md. The earlier Social Plugins section describes PR #12 behavior and is superseded by this upgrade.
