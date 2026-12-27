# SaaS administrator LINE login

The SaaS login screen provides LINE login as its primary option. Existing PIN login is retained as a fallback. No account, including a restaurant owner, is automatically granted SaaS administration rights.

## Release

After release approval, apply `security/saas_line_login.sql` once, deploy the new `saas-session` edge function using `index.ts` and `handler.js` with `verify_jwt=false` (the handler verifies LINE ID tokens or an existing opaque session itself), then publish the frontend files. Preserve the existing `LINE_LOGIN_CHANNEL_ID`; its default is the same channel as the current owner-session function. Existing restaurant LIFF configuration is reused through a dedicated mode on `dashboard.html`, which is already its LIFF endpoint. The normal owner dashboard initialization returns unchanged for ordinary visits.

The migration creates private RLS tables and service-only invoker RPCs. It replaces the established `verify_admin_pin` verifier with an implementation that additionally recognizes `line-session:` credentials. Its existing SECURITY DEFINER boundary remains necessary for existing PIN-protected RPCs to inspect private credentials; it exposes only a boolean result. The stored PIN hash is not changed. Existing business RPC parameters and behavior remain intact.

## First administrator

1. Open `admin.html` and click “เข้าสู่ระบบด้วย LINE” using the intended LINE account.
2. The edge function validates its ID token at LINE's verification endpoint, including channel/audience, issuer, subject and expiry. Browser-supplied user IDs, names and approval flags are ignored.
3. An unapproved account sees a verified display name and an access-request UUID. It receives no administrator session. The operator should ask the user to confirm that name and request code.
4. After explicit confirmation of the intended account, an authorized database operator resolves that exact request ID in `saas_admin_access_requests` and approves its channel/LINE UID in `saas_admin_line_users`, recording who approved it. Do not select an account by display name alone. No seed account or automatic approval is included in this migration.
5. The user starts LINE login again and receives a two-hour SaaS session.

Only approve the specific verified request confirmed by the user. A person who knows a public LINE user ID or a request UUID cannot use it to log in or approve themselves.

## Sessions and revocation

The opaque session credential is passed in a fragment during the same-tab handoff, bound to a per-login state in sessionStorage, immediately removed from the address bar, validated server-side before the admin panel opens, and then kept in sessionStorage. It is not stored in localStorage, and it is never placed in query parameters or sent in report/share URLs. All existing PIN-checked RPCs validate the corresponding session and active allowlist entry on every call.

Logout revokes the presented session. Setting the allowlist row inactive blocks its current sessions and future SaaS sessions immediately. Restaurant owner sessions already opened by `admin_create_owner_session` retain their existing independent two-hour expiry; this release does not change those sessions or the existing owner authentication flow.

Existing legacy admin operations still include direct table access under their pre-existing grants/RLS policies. This login feature does not retrofit those policies or claim to remedy that separate legacy access-control issue. No billing, shop, menu or printer data is rewritten by this migration.

## Verification

Run `node --test tests/*.cjs`, `npm test --prefix tests/discount-db`, and `npm test --prefix tests/table-sales-dom`. The new cases cover verified identity derivation, invalid/wrong-channel/expired token rejection, pending-account denial, private table/RPC grants, session expiry/disable/logout, unchanged PIN fallback, state-bound handoff, fragment cleanup and escaped pending names. The LINE interaction with the user's real account must be completed after release; no real account was granted rights during local testing.
