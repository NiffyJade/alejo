// @ts-nocheck (the block between the pure:start and pure:end markers is plain JavaScript so Node can test it)
// The messages a hotel starts on WhatsApp: booking confirmation, day-before reminder, checkout reminder, thank-you with a rating
// (sql/076_whatsapp_notices.sql). The database queues a line for each stay when it is due and nudges this function every 5 minutes while
// any line is waiting. The function takes the waiting lines, sends each as the Meta-approved TEMPLATE (execution/whatsapp_templates.json),
// writes the message into the guest's chat history (so staff see it in the Inbox) and reports back. It takes no input and returns only
// counts, so calling it by hand does nothing but send what is already waiting. Deployed with verify_jwt off; the access token is a secret.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const TOKEN = Deno.env.get("WHATSAPP_TOKEN") ?? "";
const GRAPH = "https://graph.facebook.com/v23.0";

// ---- pure:start (plain JavaScript on purpose: execution/test_whatsapp_notify.js runs this block in Node)
const clean = (s, n) => String(s ?? "").replace(/[\u0000-\u001f\u007f]+/g, " ").replace(/\s{2,}/g, " ").trim().slice(0, n);
const DAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const dayLabel = (iso) => {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(iso || ""));
  return m ? `${DAYS[new Date(Date.UTC(+m[1], +m[2] - 1, +m[3])).getUTCDay()]} ${+m[3]} ${MONTHS[+m[2] - 1]}` : "";
};
const nightsBetween = (a, b) => Math.max(0, Math.round((Date.parse(String(b).slice(0, 10) + "T00:00:00Z") - Date.parse(String(a).slice(0, 10) + "T00:00:00Z")) / 86400000));
const firstName = (name) => clean(String(name || "").trim().split(/\s+/)[0], 30);

// The templates as submitted to Meta. execution/test_whatsapp_notify.js checks these against execution/whatsapp_templates.json.
const TEMPLATES = {
  welcome: { name: "walkin_welcome", language: "en",
    body: "Hello {{1}}, welcome to {{2}}. We are glad to have you with us.\n\nYour stay: {{3}}\nCheck-out: {{4}}\n\nIf you need anything during your stay, such as food, directions or a late check-out, just reply here and we will help. Tap Check out below when you are ready to leave.",
    buttons: [{ text: "My booking", payload: "wa_mybooking" }, { text: "Check out", payload: "wa_checkout" }] },
  confirmed: { name: "booking_confirmed", language: "en",
    body: "Hello {{1}}, your booking at {{2}} is confirmed.\n\n{{3}}\n{{4}}\nReference: {{5}}\n\nWe look forward to welcoming you. Tap the button below to chat with us here for directions, check-in or anything else.",
    buttons: [{ text: "My booking", payload: "wa_mybooking" }] },
  reminder: { name: "stay_reminder", language: "en",
    body: "Hello {{1}}, your stay at {{2}} starts tomorrow, {{3}}.\n\nCheck-in is from {{4}}. Please bring a valid photo ID.\n\nTap Check in when you arrive to get your private stay code. Reply here if you need directions, an airport pickup or anything else.",
    buttons: [{ text: "Check in", payload: "wa_checkin" }] },
  checkout: { name: "checkout_reminder", language: "en",
    body: "Hello {{1}}, your checkout from {{2}} is today. Check-out is by {{3}}.\n\nTap Check out when you are ready. If you need late checkout, luggage storage or a ride to the airport, just reply here.",
    buttons: [{ text: "Check out", payload: "wa_checkout" }] },
  thanks: { name: "thank_you_rating", language: "en",
    body: "Thank you for staying with us, {{1}}. We hope you had a wonderful time at {{2}}.\n\nHow was your stay? Tap one of the buttons below. It takes a second and helps us look after our guests better.",
    buttons: [{ text: "Great", payload: "wa_rate_5" }, { text: "Okay", payload: "wa_rate_3" }, { text: "Not good", payload: "wa_rate_1" }] },
};
const render = (body, params) => String(body).replace(/\{\{(\d+)\}\}/g, (_m, i) => params[Number(i) - 1] ?? "");

function labelsOf(roomMap) {                          // Alejo room type -> the name the guest knows it by
  const out = {};
  for (const m of Object.values(roomMap || {})) if (m && m.type && m.name) out[String(m.type).toLowerCase()] = String(m.name);
  return out;
}
function roomsLine(rooms, labels) {                   // "2 × Studio Apartment (rooms 12, 14)"
  const byType = new Map();
  for (const r of rooms || []) { const e = byType.get(r.room_type) || { n: 0, numbers: [] }; e.n++; if (r.room_number) e.numbers.push(String(r.room_number)); byType.set(r.room_type, e); }
  return [...byType].map(([type, e]) => `${e.n > 1 ? e.n + " × " : ""}${labels[String(type).toLowerCase()] || type}${e.numbers.length ? (e.numbers.length > 1 ? " (rooms " : " (room ") + e.numbers.join(", ") + ")" : ""}`).join(", ");
}
// What to send for one waiting line, or why not. `row` is what wa_notices_claim returns.
function plan(row) {
  const t = TEMPLATES[row && row.kind], stay = (row && row.stay) || {}, statuses = Array.isArray(stay.statuses) ? stay.statuses : [];
  if (!t) return { skip: "unknown kind" };
  if (!stay.check_in || !statuses.length) return { skip: "the stay is gone" };
  const has = (s) => statuses.includes(s);
  if (row.kind === "welcome" && !(has("booked") || has("checked_in"))) return { skip: "no longer staying" };
  if (row.kind === "confirmed" && !has("booked")) return { skip: "no longer booked" };
  if (row.kind === "reminder" && (!has("booked") || has("checked_in"))) return { skip: "no longer waiting to arrive" };
  if (row.kind === "checkout" && !has("checked_in")) return { skip: "not in the house" };
  if (row.kind === "thanks" && !has("checked_out")) return { skip: "not checked out" };
  const who = firstName(row.guest_name) || "there", hotel = clean(row.hotel_name, 60) || "our hotel";
  const labels = labelsOf(row.room_map), nights = nightsBetween(stay.check_in, stay.check_out);
  const params = {
    confirmed: [who, hotel, clean(roomsLine(stay.rooms, labels), 120) || "Room", `${dayLabel(stay.check_in)} to ${dayLabel(stay.check_out)} (${nights} night${nights === 1 ? "" : "s"})`, clean((stay.rooms || []).map((r) => r.ref).join(", "), 60) || "-"],
    welcome: [who, hotel, `${clean(roomsLine(stay.rooms, labels), 90) || "Room"}, ${dayLabel(stay.check_in)} to ${dayLabel(stay.check_out)} (${nights} night${nights === 1 ? "" : "s"})`, `${dayLabel(stay.check_out)} by ${clean(row.checkout_time, 30) || "midday"}`],
    reminder: [who, hotel, dayLabel(stay.check_in), clean(row.checkin_time, 30) || "the afternoon"],
    checkout: [who, hotel, clean(row.checkout_time, 30) || "midday"],
    thanks: [who, hotel],
  }[row.kind].map((p) => clean(p, 100) || "-");
  const buttons = t.buttons.map((b) => ({ text: b.text, payload: row.kind === "thanks" ? `${b.payload}:${row.booking_id}` : b.payload }));
  return {
    template: { name: t.name, language: { code: t.language }, components: [
      { type: "body", parameters: params.map((text) => ({ type: "text", text })) },
      ...buttons.map((b, i) => ({ type: "button", sub_type: "quick_reply", index: String(i), parameters: [{ type: "payload", payload: b.payload }] })),
    ] },
    text: render(t.body, params), buttons: buttons.map((b) => b.text),
  };
}
// Meta's answer to a send: worth trying again, or not. 131026 = the number is not on WhatsApp; 132xxx = the template is missing or
// does not fit; 131030/131031/190 = the number or token is not allowed. Those do not get better by waiting.
const retryable = (status, code) => status >= 500 || status === 0 || [130429, 131056, 131000, 80007, 4, 2].includes(Number(code));
// ---- pure:end

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });

async function send(numberId: string, to: string, template: unknown): Promise<{ ok: boolean; id: string; status: number; code: number; note: string }> {
  try {
    const r = await fetch(`${GRAPH}/${numberId}/messages`, {
      method: "POST", headers: { "content-type": "application/json", authorization: "Bearer " + TOKEN },
      body: JSON.stringify({ messaging_product: "whatsapp", to, type: "template", template }), signal: AbortSignal.timeout(15000),
    });
    const out = await r.json().catch(() => ({}));
    return { ok: r.ok, id: out?.messages?.[0]?.id ?? "", status: r.status, code: out?.error?.code ?? 0, note: String(out?.error?.error_data?.details || out?.error?.message || "").slice(0, 160) };
  } catch (e) { return { ok: false, id: "", status: 0, code: 0, note: "network: " + String(e).slice(0, 100) }; }
}

Deno.serve(async () => {
  if (!TOKEN) { console.error("whatsapp-notify: WHATSAPP_TOKEN is not set"); return json({ ok: false, error: "no token" }, 500); }
  const { data: rows, error } = await db.rpc("wa_notices_claim", { p_limit: 20 });
  if (error) { console.error("claim", error.message); return json({ ok: false }, 500); }
  const counts = { sent: 0, skipped: 0, retry: 0, failed: 0 };
  for (const row of rows || []) {
    const finish = async (result: string, note: string | null, wamid: string | null) => {
      counts[result]++;
      const { error: e } = await db.rpc("wa_notices_finish", { p_id: row.id, p_result: result, p_note: note, p_wamid: wamid });
      if (e) console.error("finish", e.message);
    };
    try {
      const p = plan(row);
      if (p.skip) { await finish("skipped", p.skip, null); continue; }
      const r = await send(row.number_id, row.wa_id, p.template);
      if (!r.ok) {
        console.error("whatsapp-notify send", row.kind, r.status, r.code, r.note);
        await finish(retryable(r.status, r.code) ? "retry" : "failed", `${r.status}/${r.code} ${r.note}`, null);
        continue;
      }
      const { error: logErr } = await db.from("whatsapp_messages").insert({ hotel_id: row.hotel_id, wa_id: row.wa_id, number_id: row.number_id, name: null, direction: "out",
        wa_message_id: r.id || null, body: (p.text + (p.buttons.length ? "\n[" + p.buttons.join(" | ") + "]" : "")).slice(0, 2000) });
      if (logErr) console.error("whatsapp_messages out", logErr.message);      // the guest has it; only our copy is missing
      await finish("sent", null, r.id || null);
    } catch (e) {
      console.error("whatsapp-notify line failed", String(e));
      await finish("retry", String(e).slice(0, 150), null);
    }
  }
  return json({ ok: true, ...counts });
});
