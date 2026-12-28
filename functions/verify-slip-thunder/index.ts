import { serve } from "https://deno.land/std@0.168.0/http/server.ts"
import { createClient } from "https://esm.sh/@supabase/supabase-js@2"

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
}

function jsonResponse(payload: unknown, status = 200) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  })
}

function digits(value: unknown): string {
  return String(value ?? "").replace(/\D/g, "")
}

function maskAccount(value: unknown): string | null {
  const d = digits(value)
  if (!d) return null
  if (d.length <= 4) return "*".repeat(d.length)
  return "*".repeat(Math.max(0, d.length - 4)) + d.slice(-4)
}

function bangkokDateKey(input: Date): string {
  const parts = new Intl.DateTimeFormat("en-GB", {
    timeZone: "Asia/Bangkok",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  }).formatToParts(input)

  const year = parts.find((p) => p.type === "year")?.value
  const month = parts.find((p) => p.type === "month")?.value
  const day = parts.find((p) => p.type === "day")?.value

  if (!year || !month || !day) return ""
  return `${year}-${month}-${day}`
}

function extractAccountCandidatesFromBankInfo(bankInfo: unknown): string[] {
  const text = String(bankInfo ?? "")
  if (!text.trim()) return []

  // ดึงเฉพาะกลุ่มตัวเลขที่มีความยาวพอจะเป็นเลขบัญชี/PromptPay
  // รองรับรูปแบบมีขีด/เว้นวรรค เช่น 123-4-56789-0
  const matches = text.match(/(?:\d[\s-]?){8,15}/g) ?? []
  return [...new Set(matches.map((m) => digits(m)).filter((d) => d.length >= 8 && d.length <= 15))]
}

function getReceiverCandidates(rawReceiver: any, matchedAccount: any): string[] {
  const candidates = [
    rawReceiver?.account?.bank?.account,
    rawReceiver?.account?.proxy?.account,
    matchedAccount?.bankNumber,
  ]
    .map(digits)
    .filter(Boolean)

  return [...new Set(candidates)]
}

function accountMatches(expectedCandidates: string[], receiverCandidates: string[]): boolean {
  if (!expectedCandidates.length || !receiverCandidates.length) return false

  return expectedCandidates.some((expected) =>
    receiverCandidates.some((actual) => {
      if (!expected || !actual) return false

      // กรณี Thunder คืนเลขเต็ม
      if (expected === actual) return true

      // กรณี Thunder mask เลขบัญชี/PromptPay เช่น xxx-xxx-9836
      // หลัง normalize จะเหลือเฉพาะเลขที่มองเห็น เช่น 9836
      // ให้เทียบเฉพาะเมื่อมีเลขที่มองเห็นอย่างน้อย 4 หลัก
      if (actual.length >= 4 && actual.length < expected.length) {
        return expected.includes(actual)
      }

      // รองรับกรณีข้อมูล expected ถูก mask แต่ actual เต็ม (เผื่อในอนาคต)
      if (expected.length >= 4 && expected.length < actual.length) {
        return actual.includes(expected)
      }

      return false
    })
  )
}

serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders })
  }

  if (req.method !== "POST") {
    return jsonResponse({ status: "failed", msg: "Method not allowed" }, 405)
  }

  try {
    const body = await req.json()
    const {
      slip_url,
      amount,
      vendor_id: vendorIdFromBody,
      branch_id: branchIdFromBody,
      session_id,
      staff_quote_id,
      payment_context,
    } = body

    if (!slip_url) {
      return jsonResponse({
        status: "failed",
        msg: "ไม่พบ URL ของสลิป",
        debug: { code: "SLIP_URL_MISSING" },
      })
    }

    let expectedAmount = Number(amount)
    let vendor_id = vendorIdFromBody
    let branch_id = branchIdFromBody

    const SUPABASE_URL = Deno.env.get("SUPABASE_URL")
    const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")

    if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY) {
      console.error("Missing Supabase server secrets")
      return jsonResponse({
        status: "failed",
        msg: "เซิร์ฟเวอร์ไม่พร้อมตรวจสอบข้อมูลการชำระเงิน",
        debug: { code: "SUPABASE_SERVER_CONFIG_MISSING" },
      })
    }

    const admin = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, {
      auth: { persistSession: false },
    })

    // ==========================================================
    // PHASE 2.0: Server-side subscription entitlement
    // ตรวจเฉพาะสลิปลูกค้า (Takeaway / Dine-in) ก่อนเรียก Thunder
    // ==========================================================
    const customerPaymentContexts = [
      "CUSTOMER_ORDER",
      "RESTAURANT_TABLE_PAYMENT",
    ]


    // Dine-in: ยอด/ร้าน/สาขาต้องอ่านจาก Session ฝั่ง Server เท่านั้น
    if (payment_context === "RESTAURANT_TABLE_PAYMENT") {
      if (!session_id) {
        return jsonResponse({
          status: "failed",
          msg: "ไม่พบ Session ของโต๊ะ",
          debug: { code: "TABLE_SESSION_ID_MISSING" },
        })
      }

      const { data: tableSession, error: tableSessionError } = await admin
        .from("table_sessions")
        .select("id, vendor_id, branch_id, bill_amount, session_status, payment_status, discount_revision, running_timer_count")
        .eq("id", session_id)
        .single()

      if (tableSessionError || !tableSession) {
        console.error("Table session lookup error:", tableSessionError)
        return jsonResponse({
          status: "failed",
          msg: "ไม่พบ Session ของโต๊ะ",
          debug: { code: "TABLE_SESSION_NOT_FOUND" },
        })
      }

      if (["closed", "cancelled"].includes(String(tableSession.session_status))) {
        return jsonResponse({
          status: "failed",
          msg: "Session นี้ปิดแล้ว",
          debug: { code: "TABLE_SESSION_ALREADY_CLOSED" },
        })
      }

      expectedAmount = Number(tableSession.bill_amount)
      vendor_id = tableSession.vendor_id
      branch_id = tableSession.branch_id
      // Staff payment is bound to the exact bill and uploaded intent, never a client amount.
      const { data: activeQuotes, error: quotesError } = await admin.from("staff_payment_quotes")
        .select("id, vendor_id, branch_id, table_session_id, revision, amount, state, expires_at")
        .eq("table_session_id", session_id).in("state", ["active", "pending_review"])
      if (quotesError) return jsonResponse({status:"failed",msg:"ตรวจคำขอรับโอนไม่สำเร็จ",debug:{code:"STAFF_QUOTE_LOOKUP_FAILED"}})
      if (staff_quote_id || activeQuotes?.length) {
        const quote = activeQuotes?.find(q => q.id === staff_quote_id)
        const { data: intents, error: intentError } = quote ? await admin.from("staff_slip_submissions")
          .select("id").eq("quote_id", quote.id).eq("slip_url", slip_url).eq("mode", "auto").eq("state", "processing").limit(1)
          : { data:null, error:null }
        if (!quote || quote.vendor_id !== vendor_id || quote.state !== "active" || Date.parse(quote.expires_at) <= Date.now() ||
            quote.revision !== tableSession.discount_revision || Number(quote.amount) !== expectedAmount ||
            tableSession.running_timer_count > 0 || tableSession.session_status !== "payment_pending" || tableSession.payment_status !== "waiting_transfer" || intentError || !intents?.length) {
          return jsonResponse({status:"failed",msg:"ยอดหรือสถานะบิลเปลี่ยน ให้แคชเชียร์ตรวจรับเงิน",debug:{code:"STAFF_QUOTE_CHANGED"}})
        }
        branch_id = quote.branch_id
      }
    }

    if (customerPaymentContexts.includes(String(payment_context))) {
      if (!vendor_id) {
        return jsonResponse({
          status: "failed",
          msg: "ไม่พบรหัสร้านค้า",
          debug: { code: "VENDOR_ID_MISSING" },
        })
      }

      const { data: entitlement, error: entitlementError } = await admin.rpc(
        "check_vendor_entitlement",
        { p_vendor_id: String(vendor_id) },
      )

      if (entitlementError || !entitlement) {
        console.error("Entitlement check failed:", entitlementError)
        return jsonResponse({
          status: "failed",
          msg: "ไม่สามารถตรวจสอบสิทธิ์แพ็กเกจร้านค้าได้",
          debug: { code: "ENTITLEMENT_CHECK_FAILED" },
        })
      }

      if (entitlement.allowed !== true) {
        return jsonResponse({
          status: "failed",
          msg: entitlement.message || "แพ็กเกจร้านค้าไม่พร้อมใช้งาน",
          debug: {
            code: entitlement.code || "SUBSCRIPTION_BLOCKED",
            expires_at: entitlement.expires_at || null,
            slip_quota: entitlement.slip_quota ?? null,
          },
        })
      }

      if (Number(entitlement.slip_quota || 0) <= 0) {
        return jsonResponse({
          status: "failed",
          msg: "โควต้าตรวจสลิปของร้านหมดแล้ว กรุณาแจ้งร้านค้าเติมโควต้า",
          debug: {
            code: "SLIP_QUOTA_EXHAUSTED",
            slip_quota: Number(entitlement.slip_quota || 0),
          },
        })
      }
    }

    if (!Number.isFinite(expectedAmount) || expectedAmount <= 0) {
      return jsonResponse({
        status: "failed",
        msg: "ยอดเงินไม่ถูกต้อง",
        debug: { code: "INVALID_AMOUNT" },
      })
    }

    const THUNDER_API_KEY = Deno.env.get("THUNDER_API_KEY")
    if (!THUNDER_API_KEY) {
      console.error("ERROR: THUNDER_API_KEY is missing")
      return jsonResponse({
        status: "failed",
        msg: "เซิร์ฟเวอร์ยังไม่ได้ตั้งค่า Thunder API Key",
        debug: { code: "THUNDER_KEY_MISSING" },
      })
    }

    // ==========================================================
    // CUSTOMER_ORDER: โหลดบัญชีรับเงินที่ถูกต้องจากฐานข้อมูลก่อน
    // ==========================================================
    let expectedReceiverCandidates: string[] = []
    let expectedPaymentType = ""
    let expectedReceiverSource = ""

    if (payment_context === "CUSTOMER_ORDER" || payment_context === "RESTAURANT_TABLE_PAYMENT") {
      if (!vendor_id) {
        return jsonResponse({
          status: "failed",
          msg: "ไม่พบรหัสร้านค้า",
          debug: { code: "VENDOR_ID_MISSING" },
        })
      }

      if (branch_id) {
        const { data: branch, error: branchError } = await admin
          .from("branches")
          .select("id, merchant_id, payment_type, promptpay_number, bank_info")
          .eq("id", branch_id)
          .eq("merchant_id", vendor_id)
          .single()

        if (branchError || !branch) {
          console.error("Branch payment lookup error:", branchError)
          return jsonResponse({
            status: "failed",
            msg: "ไม่พบข้อมูลบัญชีรับเงินของสาขานี้",
            debug: { code: "BRANCH_PAYMENT_ACCOUNT_NOT_FOUND" },
          })
        }

        expectedPaymentType = String(branch.payment_type || "promptpay").toLowerCase()
        expectedReceiverSource = "branch"

        if (expectedPaymentType === "bank") {
          expectedReceiverCandidates = extractAccountCandidatesFromBankInfo(branch.bank_info)
        } else {
          const pp = digits(branch.promptpay_number)
          if (pp) expectedReceiverCandidates = [pp]
        }
      } else {
        const { data: vendor, error: vendorError } = await admin
          .from("vendors")
          .select("id, payment_type, promptpay_number, bank_info")
          .eq("id", vendor_id)
          .single()

        if (vendorError || !vendor) {
          console.error("Vendor payment lookup error:", vendorError)
          return jsonResponse({
            status: "failed",
            msg: "ไม่พบข้อมูลบัญชีรับเงินของร้านนี้",
            debug: { code: "VENDOR_PAYMENT_ACCOUNT_NOT_FOUND" },
          })
        }

        expectedPaymentType = String(vendor.payment_type || "promptpay").toLowerCase()
        expectedReceiverSource = "vendor"

        if (expectedPaymentType === "bank") {
          expectedReceiverCandidates = extractAccountCandidatesFromBankInfo(vendor.bank_info)
        } else {
          const pp = digits(vendor.promptpay_number)
          if (pp) expectedReceiverCandidates = [pp]
        }
      }

      if (!expectedReceiverCandidates.length) {
        return jsonResponse({
          status: "failed",
          msg: "ร้านค้ายังตั้งค่าบัญชีรับเงินไม่ครบ ระบบจึงไม่สามารถยืนยันสลิปได้",
          debug: {
            code: "EXPECTED_RECEIVER_ACCOUNT_MISSING",
            payment_type: expectedPaymentType || null,
            receiver_source: expectedReceiverSource || null,
          },
        })
      }
    }


    // ==========================================================
    // PACKAGE / QUOTA / BRANCH SUBSCRIPTION:
    // โหลดบัญชีกลางค่าแพ็กเกจจาก Supabase
    // ==========================================================
    const systemPaymentContexts = [
      "SUBSCRIPTION_PAYMENT",
      "QUOTA_TOPUP",
      "BRANCH_SUBSCRIPTION",
    ]

    if (systemPaymentContexts.includes(String(payment_context))) {
      const { data: systemAccount, error: systemAccountError } = await admin
        .from("system_payment_accounts")
        .select("account_code, payment_type, promptpay_number, bank_info, is_active")
        .eq("account_code", "package_payment")
        .eq("is_active", true)
        .single()

      if (systemAccountError || !systemAccount) {
        console.error("Package payment account lookup error:", systemAccountError)

        return jsonResponse({
          status: "failed",
          msg: "ยังไม่ได้ตั้งค่าบัญชีรับเงินค่าแพ็กเกจในระบบ",
          debug: { code: "PACKAGE_PAYMENT_ACCOUNT_NOT_FOUND" },
        })
      }

      expectedPaymentType = String(
        systemAccount.payment_type || "promptpay"
      ).toLowerCase()

      expectedReceiverSource = "system_package_payment"

      if (expectedPaymentType === "bank") {
        expectedReceiverCandidates =
          extractAccountCandidatesFromBankInfo(systemAccount.bank_info)
      } else {
        const pp = digits(systemAccount.promptpay_number)
        if (pp) expectedReceiverCandidates = [pp]
      }

      if (!expectedReceiverCandidates.length) {
        return jsonResponse({
          status: "failed",
          msg: "บัญชีรับเงินค่าแพ็กเกจยังตั้งค่าไม่ครบ",
          debug: {
            code: "PACKAGE_PAYMENT_ACCOUNT_INCOMPLETE",
            payment_type: expectedPaymentType || null,
          },
        })
      }
    }

    // ==========================================================
    // ตรวจสลิปกับ Thunder
    // ==========================================================
    const thunderPayload: Record<string, unknown> = {
      url: slip_url,
      matchAmount: expectedAmount,
      checkDuplicate: true,
    }

    // ขอข้อมูล account matching เพิ่มด้วย แต่การตัดสิน CUSTOMER_ORDER
    // จะเทียบกับบัญชีของร้าน/สาขาจากฐานข้อมูลอีกชั้นหนึ่ง
    if (
      payment_context === "CUSTOMER_ORDER" ||
      payment_context === "RESTAURANT_TABLE_PAYMENT" ||
      systemPaymentContexts.includes(String(payment_context))
    ) {
      thunderPayload.matchAccount = true
    }

    const response = await fetch("https://api.thunder.in.th/v2/verify/bank", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${THUNDER_API_KEY}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify(thunderPayload),
    })

    const thunderRaw = await response.text()
    console.log("THUNDER HTTP STATUS:", response.status)
    console.log("THUNDER RAW RESPONSE:", thunderRaw)

    let res: any
    try {
      res = JSON.parse(thunderRaw)
    } catch (_e) {
      return jsonResponse({
        status: "failed",
        msg: "Thunder API ตอบกลับมาไม่ใช่รูปแบบ JSON",
        debug: { code: "THUNDER_JSON_INVALID" },
      })
    }

    if (res.success !== true) {
      const errorMsg =
        res.error?.message ||
        res.message ||
        "Thunder ปฏิเสธการตรวจสอบสลิป"
      const errorCode = res.error?.code || `THUNDER_HTTP_${response.status}`

      return jsonResponse({
        status: "failed",
        msg: errorMsg,
        debug: { code: errorCode },
      })
    }

    const data = res.data || {}
    const isDuplicate = data.isDuplicate === true

    const amountInSlipRaw =
      data.amountInSlip ??
      data.rawSlip?.amount?.amount ??
      null

    const amountInSlip =
      amountInSlipRaw === null || amountInSlipRaw === undefined
        ? null
        : Number(amountInSlipRaw)

    const isAmountMatched = staff_quote_id
      ? Number.isFinite(amountInSlip) && Math.round(Number(amountInSlip)*100) === Math.round(expectedAmount*100)
      : data.isAmountMatched === true ||
      (
        Number.isFinite(amountInSlip) &&
        Math.round(Number(amountInSlip) * 100) ===
          Math.round(expectedAmount * 100)
      )

    // ==========================================================
    // CUSTOMER_ORDER: Strict checks
    // ==========================================================
    if (payment_context === "CUSTOMER_ORDER" || payment_context === "RESTAURANT_TABLE_PAYMENT") {
      const rawReceiver = data.rawSlip?.receiver || null
      const matchedAccount = data.matchedAccount || null
      const receiverCandidates = getReceiverCandidates(rawReceiver, matchedAccount)

      const slipDateRaw = data.rawSlip?.date || null
      const slipDate = slipDateRaw ? new Date(slipDateRaw) : null

      const todayBangkok = bangkokDateKey(new Date())
      const slipDateBangkok =
        slipDate && !Number.isNaN(slipDate.getTime())
          ? bangkokDateKey(slipDate)
          : ""

      // 1. Duplicate -> reject
      if (isDuplicate) {
        return jsonResponse({
          status: "failed",
          msg: "สลิปนี้ถูกใช้งานแล้ว กรุณาใช้สลิปใหม่",
          debug: {
            code: "DUPLICATE_SLIP",
            is_duplicate: true,
          },
        })
      }

      // 2. Receiver ต้องอ่านได้
      if (!receiverCandidates.length) {
        return jsonResponse({
          status: "failed",
          msg: "ระบบไม่สามารถยืนยันบัญชีผู้รับเงินปลายทางจากสลิปนี้ได้",
          debug: {
            code: "RECEIVER_ACCOUNT_UNVERIFIED",
            expected_receiver_masked: expectedReceiverCandidates.map(maskAccount),
            receiver_in_slip_masked: [],
          },
        })
      }

      // 3. Receiver ต้องตรงร้าน/สาขา
      // Staff auto-close requires a full account match; masked/ambiguous data goes to cashier review.
      const receiverMatched = staff_quote_id
        ? expectedReceiverCandidates.some(expected => receiverCandidates.includes(expected))
        : accountMatches(expectedReceiverCandidates, receiverCandidates)

      if (!receiverMatched) {
        return jsonResponse({
          status: "failed",
          msg: "บัญชีผู้รับเงินในสลิปไม่ตรงกับบัญชีรับเงินของร้าน",
          debug: {
            code: "RECEIVER_ACCOUNT_MISMATCH",
            expected_receiver_masked: expectedReceiverCandidates.map(maskAccount),
            receiver_in_slip_masked: receiverCandidates.map(maskAccount),
            receiver_source: expectedReceiverSource,
          },
        })
      }

      // 4. Date ต้องอ่านได้
      if (!slipDateBangkok) {
        return jsonResponse({
          status: "failed",
          msg: "ระบบไม่สามารถยืนยันวันที่ทำรายการในสลิปได้",
          debug: {
            code: "SLIP_DATE_UNVERIFIED",
            slip_date: slipDateRaw,
            today_bangkok: todayBangkok,
          },
        })
      }

      // 5. Date ต้องเป็นวันนี้ตาม Asia/Bangkok
      if (slipDateBangkok !== todayBangkok) {
        return jsonResponse({
          status: "failed",
          msg: "วันที่ในสลิปไม่ใช่วันที่ปัจจุบัน กรุณาใช้สลิปของรายการนี้",
          debug: {
            code: "SLIP_DATE_MISMATCH",
            slip_date: slipDateBangkok,
            today_bangkok: todayBangkok,
          },
        })
      }

      // 6. Amount ไม่ตรง -> ส่ง code เดิม เพื่อให้ customer.html เข้า pending
      if (!isAmountMatched) {
        return jsonResponse({
          status: "failed",
          msg: `ยอดเงินในสลิป (${amountInSlip ?? "-"} บาท) ไม่ตรงกับยอดออเดอร์ (${expectedAmount} บาท)`,
          debug: {
            code: "AMOUNT_UNMATCHED",
            amountInSlip,
            amountInOrder: expectedAmount,
            slip_date: slipDateBangkok,
            today_bangkok: todayBangkok,
          },
        })
      }

      let tableCloseResult: any = null
      let quotaResult: any = null
      const quotaUsageKey = String(slip_url)

      if (payment_context === "RESTAURANT_TABLE_PAYMENT") {
        // Quota + close table in one DB transaction. If close fails, quota rollback too.
        const { data: combinedData, error: combinedError } = await admin.rpc(
          staff_quote_id ? "staff_verified_quote_close" : "consume_quota_and_close_table",
          staff_quote_id ? { p_quote: staff_quote_id, p_slip_url: String(slip_url) } : {
            p_vendor_id: String(vendor_id),
            p_branch_id: branch_id || null,
            p_session_id: session_id,
            p_usage_key: quotaUsageKey,
          },
        )

        if (combinedError || !combinedData || combinedData.success !== true) {
          console.error("Quota/close table failed:", combinedError, combinedData)
          return jsonResponse({
            status: "failed",
            msg: combinedData?.message || "ตรวจสลิปผ่าน แต่ไม่สามารถตัดโควต้า/ปิดโต๊ะได้",
            debug: {
              code: combinedData?.code || "QUOTA_OR_TABLE_CLOSE_FAILED",
              quota: combinedData?.quota || null,
            },
          })
        }

        quotaResult = combinedData.quota || null
        tableCloseResult = combinedData.table_close || null
      } else {
        // Takeaway: consume 1 quota only after all Thunder strict checks passed.
        const { data: consumeData, error: consumeError } = await admin.rpc(
          "consume_vendor_slip_quota",
          {
            p_vendor_id: String(vendor_id),
            p_branch_id: branch_id || null,
            p_payment_context: "CUSTOMER_ORDER",
            p_usage_key: quotaUsageKey,
          },
        )

        if (consumeError || !consumeData || consumeData.success !== true) {
          console.error("Slip quota consume failed:", consumeError, consumeData)
          return jsonResponse({
            status: "failed",
            msg: consumeData?.message || "ตรวจสลิปผ่าน แต่ไม่สามารถตัดโควต้าร้านค้าได้",
            debug: {
              code: consumeData?.code || "SLIP_QUOTA_CONSUME_FAILED",
              remaining: consumeData?.remaining ?? null,
            },
          })
        }

        quotaResult = consumeData
      }

      return jsonResponse({
        status: "success",
        msg: "สลิปถูกต้อง",
        data: {
          amountInSlip,
          isAmountMatched: true,
          isDuplicate: false,
          receiverMatched: true,
          dateMatched: true,
          slipDate: slipDateBangkok,
          tableClosed: payment_context === "RESTAURANT_TABLE_PAYMENT",
          tableCloseResult,
          quotaRemaining: quotaResult?.remaining ?? quotaResult?.quota_after ?? null,
          quotaConsumed: quotaResult?.already_consumed === true ? false : true,
        },
      })
    }


    // ==========================================================
    // ค่าแพ็กเกจ / ต่ออายุ / เติมโควต้า / ค่าสาขา
    // ต้องตรวจ duplicate + amount + receiver
    // ==========================================================
    if (systemPaymentContexts.includes(String(payment_context))) {
      if (isDuplicate) {
        return jsonResponse({
          status: "failed",
          msg: "สลิปนี้ถูกใช้งานซ้ำแล้ว",
          debug: { code: "DUPLICATE_SLIP" },
        })
      }

      if (!isAmountMatched) {
        return jsonResponse({
          status: "failed",
          msg: `ยอดเงินในสลิป (${amountInSlip ?? "-"} บาท) ไม่ตรงกับยอดที่ต้องชำระ (${expectedAmount} บาท)`,
          debug: {
            code: "AMOUNT_UNMATCHED",
            amountInSlip,
            amountInOrder: expectedAmount,
          },
        })
      }

      const rawReceiver = data.rawSlip?.receiver || null
      const matchedAccount = data.matchedAccount || null
      const receiverCandidates = getReceiverCandidates(rawReceiver, matchedAccount)

      if (!receiverCandidates.length) {
        return jsonResponse({
          status: "failed",
          msg: "ระบบไม่สามารถยืนยันบัญชีผู้รับเงินปลายทางจากสลิปนี้ได้",
          debug: {
            code: "RECEIVER_ACCOUNT_UNVERIFIED",
            expected_receiver_masked: expectedReceiverCandidates.map(maskAccount),
            receiver_in_slip_masked: [],
          },
        })
      }

      const receiverMatched = accountMatches(
        expectedReceiverCandidates,
        receiverCandidates,
      )

      if (!receiverMatched) {
        return jsonResponse({
          status: "failed",
          msg: "บัญชีผู้รับเงินในสลิปไม่ตรงกับบัญชีรับเงินค่าแพ็กเกจ NPX",
          debug: {
            code: "PACKAGE_RECEIVER_ACCOUNT_MISMATCH",
            expected_receiver_masked: expectedReceiverCandidates.map(maskAccount),
            receiver_in_slip_masked: receiverCandidates.map(maskAccount),
            receiver_source: expectedReceiverSource,
          },
        })
      }

      return jsonResponse({
        status: "success",
        msg: "สลิปถูกต้อง",
        data: {
          amountInSlip,
          isAmountMatched: true,
          isDuplicate: false,
          receiverMatched: true,
          receiverSource: expectedReceiverSource,
        },
      })
    }

    // ==========================================================
    // Context อื่น ๆ: คง behavior เดิม เพื่อไม่กระทบ Subscription
    // ==========================================================
    if (isDuplicate) {
      return jsonResponse({
        status: "failed",
        msg: "สลิปนี้ถูกใช้งานซ้ำแล้ว",
        debug: { code: "DUPLICATE_SLIP" },
      })
    }

    if (!isAmountMatched) {
      return jsonResponse({
        status: "failed",
        msg: `ยอดเงินในสลิป (${amountInSlip ?? "-"} บาท) ไม่ตรงกับยอดที่ต้องชำระ (${expectedAmount} บาท)`,
        debug: {
          code: "AMOUNT_UNMATCHED",
          amountInSlip,
          amountInOrder: expectedAmount,
        },
      })
    }

    return jsonResponse({
      status: "success",
      msg: "สลิปถูกต้อง",
      data: {
        amountInSlip,
        isAmountMatched: true,
        isDuplicate: false,
      },
    })
  } catch (error) {
    console.error("EDGE FUNCTION EXCEPTION:", error)
    return jsonResponse({
      status: "failed",
      msg: error instanceof Error ? error.message : "เกิดข้อผิดพลาดในระบบตรวจสอบ",
      debug: { code: "EDGE_FUNCTION_ERROR" },
    })
  }
})

