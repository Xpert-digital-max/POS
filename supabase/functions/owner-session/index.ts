// owner-session: exchange a LINE (LIFF) ID token for a short-lived owner session token.
// The browser cannot be trusted to say which LINE user it is, so the ID token is verified with LINE here.
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  let body: { id_token?: string };
  try { body = await req.json(); } catch { return json({ error: "bad_json" }, 400); }
  const idToken = body?.id_token;
  if (!idToken || typeof idToken !== "string") return json({ error: "missing_id_token" }, 400);

  // All LIFF IDs of this project start with the LINE Login channel ID.
  const channelId = Deno.env.get("LINE_LOGIN_CHANNEL_ID") ?? "2011794866";
  const verify = await fetch("https://api.line.me/oauth2/v2.1/verify", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ id_token: idToken, client_id: channelId }),
  });
  if (!verify.ok) return json({ error: "invalid_id_token" }, 401);
  const claims = await verify.json();
  const lineUid: string | undefined = claims?.sub;
  if (!lineUid) return json({ error: "invalid_id_token" }, 401);

  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: vendor, error: vErr } = await sb
    .from("vendors").select("id").eq("line_owner_uid", lineUid).maybeSingle();
  if (vErr) return json({ error: "lookup_failed" }, 500);
  if (!vendor) return json({ error: "vendor_not_found" }, 404);

  const { data: sess, error: sErr } = await sb
    .from("owner_sessions")
    .insert({ vendor_id: vendor.id, role: "owner", line_uid: lineUid })
    .select("token, expires_at").single();
  if (sErr || !sess) return json({ error: "session_failed" }, 500);

  return json({ token: sess.token, vendor_id: vendor.id, expires_at: sess.expires_at });
});
