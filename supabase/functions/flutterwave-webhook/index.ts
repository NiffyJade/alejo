// @ts-nocheck (the block between the pure:start and pure:end markers is plain JavaScript so Node can test it)
// Flutterwave calls this when something happens on a hotel's account (sql/048_flutterwave_webhook.sql). A successful website
// charge is recorded on its booking. The request is proved by the "verif-hash" header: the secret hash typed into that hotel's
// Flutterwave dashboard. No Flutterwave API key is used here. Deployed with verify_jwt off (Flutterwave has no login).
// A charge whose reference is one of the WhatsApp payment links (sql/074) first has its booking written (wa_order_complete) and the guest
// told on WhatsApp; the normal recording of the payment then follows, exactly as for a website booking.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const WA_TOKEN = Deno.env.get("WHATSAPP_TOKEN") ?? "";
const FOLLOW_UP_MS = 100_000;   // how long a payment may wait for its booking before staff are told (inside the function's time limit)

// ---- pure:start (plain JavaScript on purpose: execution/test_flutterwave_webhook.js runs this block in Node)
const text = (v, n) => String(v ?? "").trim().slice(0, n);
// The charge in a webhook message, or null for anything else (payouts, subscriptions ...). Handles the older flat shape too.
function readCharge(body) {
  if (!body || typeof body !== "object") return null;
  const event = text(body.event, 40);
  if (event && event !== "charge.completed") return null;
  const d = body.data && typeof body.data === "object" ? body.data : body;
  const ref = text(d.tx_ref ?? d.txRef, 80), id = text(d.id, 60), amount = Number(d.amount);
  if (!ref || !id || !Number.isFinite(amount)) return null;
  const c = d.customer && typeof d.customer === "object" ? d.customer : (body.customer || {});
  return { id, ref, amount, currency: text(d.currency, 8).toUpperCase(), status: text(d.status, 20).toLowerCase(),
    name: text(c.name ?? c.fullName, 80), phone: text(c.phone_number ?? c.phone, 30) };
}
// ---- pure:end

const sha = async (s) => [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)))].map((b) => b.toString(16).padStart(2, "0")).join("");
const reply = (status) => new Response(null, { status });

// the hotel's own bot tells its own staff group; plain text, so nothing a payer typed is treated as formatting
async function tellStaff(hotelId, message) {
  const [{ data: hotel }, { data: secret }] = await Promise.all([
    db.from("hotels").select("staff_chat_id").eq("id", hotelId).maybeSingle(),
    db.from("hotel_secrets").select("telegram_bot_token").eq("hotel_id", hotelId).maybeSingle(),
  ]);
  if (!hotel?.staff_chat_id || !secret?.telegram_bot_token) return;
  try {
    const r = await fetch(`https://api.telegram.org/bot${secret.telegram_bot_token}/sendMessage`, {
      method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ chat_id: hotel.staff_chat_id, text: message.slice(0, 3500), disable_web_page_preview: true }), signal: AbortSignal.timeout(8000),
    });
    if (!r.ok) console.error("staff alert", r.status);
  } catch { console.error("staff alert failed"); }          // never log the URL: it holds the token
}

// A paid WhatsApp order: write the booking, tell the guest on WhatsApp and the staff group. Never allowed to stop the payment being recorded.
async function completeWhatsApp(hotelId, charge) {
  const { data, error } = await db.rpc("wa_order_complete", { p_hotel: hotelId, p_ref: charge.ref, p_amount: charge.amount });
  if (error) { console.error("wa_order_complete", error.message); return; }
  if (!data?.ok || data.duplicate || !data.message) return;
  if (WA_TOKEN && data.number_id && data.wa_id) {
    try {
      const r = await fetch(`https://graph.facebook.com/v23.0/${data.number_id}/messages`, {
        method: "POST", headers: { "content-type": "application/json", authorization: "Bearer " + WA_TOKEN },
        body: JSON.stringify({ messaging_product: "whatsapp", to: data.wa_id, type: "text", text: { body: String(data.message).slice(0, 3800) } }), signal: AbortSignal.timeout(10000),
      });
      if (!r.ok) console.error("whatsapp confirmation", r.status);
      await db.from("whatsapp_messages").insert({ hotel_id: hotelId, wa_id: data.wa_id, number_id: data.number_id, direction: "out", body: String(data.message).slice(0, 2000), outcome: "answered" });
    } catch { console.error("whatsapp confirmation failed"); }       // never log the URL
  }
  if (data.alert) await tellStaff(hotelId, (data.booked ? "🆕 " : "⚠️ ") + data.alert);
}

async function followUp(hotelId, txId) {
  await new Promise((resolve) => setTimeout(resolve, FOLLOW_UP_MS));
  const { data, error } = await db.rpc("flw_follow_up", { p_hotel: hotelId, p_tx_id: txId });
  if (error) console.error("flw_follow_up", error.message);
  else if (data?.alert) await tellStaff(hotelId, "⚠️ " + data.alert);
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return reply(405);
  const given = req.headers.get("verif-hash") ?? "";
  if (!given || given.length > 200) return reply(401);
  let body;
  try { const raw = await req.text(); if (raw.length > 50000) return reply(413); body = JSON.parse(raw); } catch { return reply(400); }

  try {
    const charge = readCharge(body);
    const hash = await sha(given);
    if (!charge) {                                           // another kind of event: acknowledge it, but only to a caller who knows the hash
      const { data } = await db.from("web_channels").select("hotel_id").eq("flw_hash", hash).maybeSingle();
      return reply(data ? 200 : 401);
    }
    if (charge.status === "successful" && (charge.currency || "NGN") === "NGN" && /^[a-z0-9-]+-wa-[0-9a-f]+$/i.test(charge.ref)) {     // one of the WhatsApp payment links
      try {
        const { data: ch } = await db.from("web_channels").select("hotel_id").eq("flw_hash", hash).maybeSingle();
        if (ch?.hotel_id) await completeWhatsApp(ch.hotel_id, charge);
      } catch (e) { console.error("whatsapp order", String(e)); }
    }
    const { data, error } = await db.rpc("flw_receive", { p_hash: hash, p_tx_id: charge.id, p_ref: charge.ref, p_amount: charge.amount,
      p_currency: charge.currency, p_status: charge.status, p_name: charge.name || null, p_phone: charge.phone || null });
    if (error) throw new Error("flw_receive: " + error.message);
    if (!data?.ok) return reply(401);
    if (data.alert) await tellStaff(data.hotel_id, (data.state === "recorded" && !(data.over > 0) ? "✅ " : "⚠️ ") + data.alert);
    if (data.state === "waiting") {
      const later = followUp(data.hotel_id, data.tx_id);
      if (globalThis.EdgeRuntime?.waitUntil) globalThis.EdgeRuntime.waitUntil(later);   // answer Flutterwave now, check again later
      else await later;
    }
    return reply(200);
  } catch (e) {
    console.error("flutterwave-webhook failed", String(e));
    return reply(500);                                       // Flutterwave tries again (when retries are switched on)
  }
});
