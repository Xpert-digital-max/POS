// billing-apply: server-side package / quota / branch payments.
// The browser only says WHICH plan and WHICH slip. Price, days, quota and commission come from billing_plans,
// the slip is verified by verify-slip-thunder with that server-side price, and the result is applied in one DB transaction.
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });
const fail = (msg: string, code: string, extra: Record<string, unknown> = {}) =>
  json({ status: "failed", msg, debug: { code, ...extra } });

const CONTEXT: Record<string, string> = {
  subscription: "SUBSCRIPTION_PAYMENT",
  topup: "QUOTA_TOPUP",
  branch: "BRANCH_SUBSCRIPTION",
};
const MAX_FAILED_PER_HOUR = 10; // every verify call costs money at Thunder

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ status: "failed", msg: "method_not_allowed" }, 405);

  let body: any;
  try { body = await req.json(); } catch { return fail("คำขอไม่ถูกต้อง", "BAD_JSON"); }
  const { token, kind, plan_id, slip_url, branch_id } = body ?? {};
  if (!token || !CONTEXT[String(kind)] || !plan_id || !slip_url) return fail("ข้อมูลไม่ครบ", "MISSING_PARAMS");

  const url = Deno.env.get("SUPABASE_URL")!;
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const sb = createClient(url, key, { auth: { persistSession: false } });

  // Only slips uploaded to our own bucket.
  if (!String(slip_url).startsWith(`${url}/storage/v1/object/public/slip-images/`)) {
    return fail("ที่อยู่สลิปไม่ถูกต้อง", "SLIP_URL_NOT_ALLOWED");
  }

  // Owner session (a SaaS-admin session cannot pay on behalf of a merchant).
  const { data: sess } = await sb.from("owner_sessions").select("vendor_id, role")
    .eq("token", token).gt("expires_at", new Date().toISOString()).maybeSingle();
  if (!sess || sess.role !== "owner") return fail("เซสชันหมดอายุ กรุณาเปิดหน้าใหม่จาก LINE", "INVALID_SESSION");
  const vendorId = sess.vendor_id as string;

  const { data: plan } = await sb.from("billing_plans").select("price")
    .eq("plan_id", plan_id).eq("kind", kind).eq("is_active", true).maybeSingle();
  if (!plan) return fail("ไม่พบแพ็กเกจ", "PLAN_NOT_FOUND");

  if (kind === "branch") {
    if (!branch_id) return fail("ไม่พบสาขา", "BRANCH_REQUIRED");
    const { data: b } = await sb.from("branches").select("id").eq("id", branch_id).eq("merchant_id", vendorId).maybeSingle();
    if (!b) return fail("ไม่พบสาขา", "BRANCH_NOT_FOUND");
  }

  // Throttle repeated failures.
  const since = new Date(Date.now() - 3600_000).toISOString();
  const { count } = await sb.from("payment_transactions").select("id", { count: "exact", head: true })
    .eq("vendor_id", vendorId).neq("verification_status", "success").gt("created_at", since);
  if ((count ?? 0) >= MAX_FAILED_PER_HOUR) return fail("ตรวจสลิปผิดพลาดหลายครั้ง กรุณาลองใหม่ภายหลัง", "TOO_MANY_ATTEMPTS");

  // Verify the slip against the SERVER-SIDE price.
  const vr = await fetch(`${url}/functions/v1/verify-slip-thunder`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${key}`, apikey: key },
    body: JSON.stringify({
      slip_url, amount: Number(plan.price), vendor_id: vendorId,
      branch_id: kind === "branch" ? branch_id : null, payment_context: CONTEXT[kind],
    }),
  });
  let verify: any;
  try { verify = await vr.json(); } catch { return fail("ระบบตรวจสลิปตอบกลับผิดรูปแบบ", "VERIFY_BAD_RESPONSE"); }

  if (verify?.status !== "success") {
    await sb.from("payment_transactions").insert({
      vendor_id: vendorId, branch_id: kind === "branch" ? branch_id : null, payment_context: CONTEXT[kind],
      amount_expected: Number(plan.price), amount_in_slip: verify?.data?.amountInSlip ?? verify?.debug?.amountInSlip ?? null,
      slip_url, verification_status: verify?.status ?? "failed",
      is_duplicate: verify?.debug?.code === "DUPLICATE_SLIP", raw_response: verify,
    });
    return json(verify ?? { status: "failed", msg: "ตรวจสลิปไม่ผ่าน" });
  }

  const { data: applied, error } = await sb.rpc("apply_billing_payment", {
    p_vendor_id: vendorId, p_kind: kind, p_plan_id: plan_id,
    p_branch_id: kind === "branch" ? branch_id : null,
    p_slip_url: slip_url, p_amount_in_slip: verify?.data?.amountInSlip ?? null, p_raw: verify,
  });
  if (error) {
    const m = String(error.message || "");
    if (m.includes("SLIP_ALREADY_USED")) return fail("สลิปนี้ถูกใช้งานแล้ว", "DUPLICATE_SLIP");
    console.error("apply_billing_payment failed:", error);
    return fail("ตรวจสลิปผ่านแต่บันทึกแพ็กเกจไม่สำเร็จ กรุณาติดต่อแอดมิน", "APPLY_FAILED");
  }
  return json({ status: "success", msg: "สลิปถูกต้อง", data: verify.data ?? null, applied });
});
