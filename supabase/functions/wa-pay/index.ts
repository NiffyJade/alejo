// @ts-nocheck (the block between the pure:start and pure:end markers is plain JavaScript so Node can test it)
// What Alejo's WhatsApp payment page (website/pay) needs to know about one order: how much, for what, whose Flutterwave PUBLIC key to open
// the popup with, and whether the booking has been made yet (sql/074, sql/077). Read only. The reference in the link is the proof the
// guest got it from the chat; it is long and random, and the answer holds nothing a payer does not already see on the page.
// The amount here is only what the page shows: what counts is what Flutterwave tells the webhook was paid, and an amount below the
// order's is never booked (wa_order_complete). Deployed with verify_jwt off.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const ORIGIN = "https://alejo-nine.vercel.app";

// ---- pure:start (plain JavaScript on purpose: execution/test_wa_pay.js runs this block in Node)
const clean = (s, n) => String(s ?? "").replace(/[\u0000-\u001f\u007f]+/g, " ").replace(/\s+/g, " ").trim().slice(0, n);
const refOk = (r) => /^[a-z0-9-]{2,40}-wa-[0-9a-f]{10,32}$/.test(String(r || ""));
const DAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const dayLabel = (iso) => {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(iso || ""));
  return m ? `${DAYS[new Date(Date.UTC(+m[1], +m[2] - 1, +m[3])).getUTCDay()]} ${+m[3]} ${MONTHS[+m[2] - 1]}` : "";
};
const nightsBetween = (a, b) => Math.max(0, Math.round((Date.parse(String(b).slice(0, 10) + "T00:00:00Z") - Date.parse(String(a).slice(0, 10) + "T00:00:00Z")) / 86400000));
const goodKey = (k) => /^FLWPUBK(_TEST)?-[A-Za-z0-9_\-]{10,}$/.test(String(k || ""));
// order: a whatsapp_orders row. roomMap: the hotel website's room list. Returns what the page may know.
function shape({ order, roomMap, hotelName, publicKey, displayPhone, now }) {
  if (!order) return { ok: false, reason: "unknown" };
  const names = (order.rooms || []).map((x) => `${Number(x.qty) > 1 ? x.qty + " × " : ""}${clean((roomMap && roomMap[x.id] && roomMap[x.id].name) || "Room", 60)}`).join(", ");
  const n = nightsBetween(order.check_in, order.check_out);
  const expired = order.status === "awaiting" && Date.parse(order.expires_at) < now;
  const status = expired ? "expired" : order.status;
  const out = { ok: true, status, hotel: clean(hotelName, 80), what: names, when: `${dayLabel(order.check_in)} to ${dayLabel(order.check_out)} (${n} night${n === 1 ? "" : "s"})`,
    amount: Number(order.amount), currency: "NGN", name: clean(order.name, 80), phone: "+" + String(order.wa_id).replace(/\D/g, ""),
    wa_link: "https://wa.me/" + String(displayPhone || "").replace(/\D/g, "") };
  if (status === "awaiting") {
    if (!goodKey(publicKey)) return { ok: false, reason: "not_set_up" };
    out.public_key = publicKey;
  }
  return out;
}
// ---- pure:end

const headers = { "content-type": "application/json", "access-control-allow-origin": ORIGIN, "cache-control": "no-store", vary: "origin" };
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: { ...headers, "access-control-allow-methods": "GET", "access-control-allow-headers": "content-type" } });
  if (req.method !== "GET") return json({ ok: false, reason: "get_only" }, 405);
  const ref = new URL(req.url).searchParams.get("ref") ?? "";
  if (!refOk(ref)) return json({ ok: false, reason: "unknown" }, 404);
  const { data: order } = await db.from("whatsapp_orders").select("*").eq("ref", ref).maybeSingle();
  if (!order) return json({ ok: false, reason: "unknown" }, 404);
  const [{ data: ch }, { data: sec }, { data: num }, { data: nameRow }, { data: hotel }] = await Promise.all([
    db.from("web_channels").select("room_map").eq("hotel_id", order.hotel_id).maybeSingle(),
    db.from("hotel_secrets").select("flutterwave_public_key").eq("hotel_id", order.hotel_id).maybeSingle(),
    db.from("whatsapp_numbers").select("display_phone").eq("phone_number_id", order.number_id ?? "").maybeSingle(),
    db.from("hotel_settings").select("value").eq("hotel_id", order.hotel_id).eq("key", "HOTEL_NAME").maybeSingle(),
    db.from("hotels").select("name").eq("id", order.hotel_id).maybeSingle(),
  ]);
  const out = shape({ order, roomMap: ch?.room_map, hotelName: (nameRow?.value || "").trim() || hotel?.name || "the hotel", publicKey: sec?.flutterwave_public_key, displayPhone: num?.display_phone, now: Date.now() });
  return json(out, out.ok ? 200 : 404);
});
