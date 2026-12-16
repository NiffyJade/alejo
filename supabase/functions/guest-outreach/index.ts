// @ts-nocheck (the block between the pure:start and pure:end markers is plain JavaScript so Node can test it)
// The only door the hotel's sender program (execution/telegram_sender.py) uses to reach the database (sql/061_guest_outreach.sql).
// It needs the shared key in the x-sender-key header, and offers three things and nothing else:
//   claim  -> the first messages that may be sent right now: { id, phone (+234...), text }
//   done   -> { id, status } what happened to one message (sent, not_on_telegram, bad_number, retry, failed)
//   optout -> { id } the guest wrote STOP: never message that number again
//   ping   -> { ok } proves the key (takes nothing)
// The program never holds the service key. Deployed with verify_jwt off; the key is filled in at deploy time (__ENV:GUEST_SENDER_KEY__).
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const SENDER_KEY = "__ENV:GUEST_SENDER_KEY__";

// ---- pure:start (plain JavaScript on purpose: execution/test_guest_outreach.js runs this block in Node)
const clean = (s, n) => String(s ?? "").replace(/[\u0000-\u001f\u007f]+/g, " ").replace(/\s+/g, " ").trim().slice(0, n);
const DAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const day = (iso) => {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(iso || ""));
  return m ? `${DAYS[new Date(Date.UTC(+m[1], +m[2] - 1, +m[3])).getUTCDay()]} ${+m[3]} ${MONTHS[+m[2] - 1]}` : "";
};
const nights = (a, b) => Math.max(0, Math.round((Date.parse(String(b).slice(0, 10) + "T00:00:00Z") - Date.parse(String(a).slice(0, 10) + "T00:00:00Z")) / 86400000));
const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;
const localDay = (at, tz) => { try { const d = new Date(at).toLocaleDateString("en-CA", { timeZone: tz || "Africa/Lagos" }); return /^\d{4}-\d{2}-\d{2}$/.test(d) ? d : ""; } catch { return ""; } };

// A Nigerian number written any usual way, as +234XXXXXXXXXX; another country's number only when it carries its + sign. null: cannot be used.
function e164(raw) {
  const s = String(raw ?? "").trim();
  let d = s.replace(/\D/g, "");
  if (!d) return null;
  if (s.startsWith("+")) return d.length >= 8 && d.length <= 15 && !d.startsWith("0") ? "+" + d : null;
  if (d.startsWith("00")) d = d.slice(2);
  else if (d.startsWith("234") && d.length === 13) return "+" + d;
  else if (d.startsWith("0") && d.length === 11) return "+234" + d.slice(1);
  else if (d.length === 10 && /^[789]/.test(d)) return "+234" + d;
  return d.length >= 8 && d.length <= 15 && !d.startsWith("0") && d.startsWith("234") ? "+" + d : null;
}
const firstName = (n) => { const w = clean(n, 60).split(" ")[0] || ""; return w ? w[0].toUpperCase() + w.slice(1) : ""; };
const roomOf = (r) => clean(r.room_type, 40) + (r.room_number ? `, room ${clean(r.room_number, 12)}` : "");
const roomsLine = (rooms) => {
  const c = new Map();
  for (const r of rooms) c.set(roomOf(r), (c.get(roomOf(r)) || 0) + 1);
  return [...c].map(([k, n]) => (n > 1 ? `${n} × ${k}` : k)).join(", ") + (rooms.length > 1 ? ` (${plural(rooms.length, "room", "rooms")})` : "");
};

// The first message a brand-new guest gets: what was booked, and the hotel bot's link (Start links them; the bot does the rest).
function message(row) {
  const rooms = Array.isArray(row.rooms) && row.rooms.length ? row.rooms : null;
  if (!rooms || !row.bot || !row.token) return null;
  const hotel = clean(row.hotel_name, 60) || "the hotel", name = firstName(row.guest), here = row.status === "checked_in";
  const link = `https://t.me/${clean(row.bot, 64)}?start=${clean(row.token, 64)}`;
  const lines = [here ? `Welcome to ${hotel}${name ? ", " + name : ""}! You are checked in.` : `Hello${name ? " " + name : ""}, thank you for choosing ${hotel}. Your booking is confirmed.`, "", roomsLine(rooms)];
  const same = rooms.every((r) => r.check_in === rooms[0].check_in && r.check_out === rooms[0].check_out);
  if (same) {
    if (!here) lines.push(`Check-in: ${day(rooms[0].check_in)}`);
    lines.push(`Check-out: ${day(rooms[0].check_out)} (${plural(nights(rooms[0].check_in, rooms[0].check_out), "night", "nights")})`);
  } else {
    lines.push(...rooms.map((r) => `• ${roomOf(r)}: ${day(r.check_in)} to ${day(r.check_out)}`));
  }
  lines.push("", "Tap this link, then Start, to get your booking updates here and to ask us anything:", link, "", "If you do not want messages from us, reply STOP.");
  return lines.join("\n").slice(0, 3500);
}

// rows = what claim_guest_outreach() returned -> what the program sends. A line that cannot be sent is reported back with why.
function compose(rows) {
  const send = [], bad = [];
  for (const row of rows || []) {
    if (!row) continue;
    const phone = e164(row.phone), text = message(row);
    if (!phone) bad.push({ id: row.id, status: "bad_number" });
    else if (!text) bad.push({ id: row.id, status: "failed", note: "nothing to say: no rooms, bot or link" });
    else send.push({ id: row.id, phone, text });
  }
  return { send, bad };
}
// ---- pure:end

const json = (o, status = 200) => new Response(JSON.stringify(o), { status, headers: { "content-type": "application/json" } });
const same = (a, b) => { if (a.length !== b.length) return false; let d = 0; for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i); return d === 0; };
const STATUSES = ["sent", "not_on_telegram", "bad_number", "retry", "failed"];

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "POST only." }, 405);
  const key = req.headers.get("x-sender-key") || "";
  if (!SENDER_KEY || SENDER_KEY.startsWith("__ENV") || !same(key, SENDER_KEY)) return json({ error: "No." }, 401);
  let body;
  try { body = JSON.parse(await req.text()); } catch { return json({ error: "Send JSON." }, 400); }
  try {
    if (body.action === "ping") return json({ ok: true });                       // lets the program prove its key works without taking a message
    if (body.action === "claim") {
      const { data, error } = await db.rpc("claim_guest_outreach", { p_limit: Math.max(1, Math.min(Number(body.limit) || 3, 10)) });
      if (error) throw new Error("claim: " + error.message);
      const { send, bad } = compose(data);
      for (const b of bad) await db.rpc("finish_guest_outreach", { p_id: b.id, p_status: b.status, p_note: b.note || null });
      return json({ ok: true, items: send });
    }
    if (body.action === "done") {
      const id = Number(body.id), status = String(body.status || "");
      if (!Number.isInteger(id) || !STATUSES.includes(status)) return json({ error: "Bad request." }, 400);
      const { error } = await db.rpc("finish_guest_outreach", { p_id: id, p_status: status, p_note: clean(body.note, 200) || null });
      if (error) throw new Error("done: " + error.message);
      return json({ ok: true });
    }
    if (body.action === "optout") {
      const id = Number(body.id);
      if (!Number.isInteger(id)) return json({ error: "Bad request." }, 400);
      const { data, error } = await db.rpc("optout_guest_outreach", { p_id: id });
      if (error) throw new Error("optout: " + error.message);
      return json({ ok: true, found: data === true });
    }
    return json({ error: "Unknown action." }, 400);
  } catch (e) { console.error(String(e)); return json({ error: "Something went wrong." }, 500); }
});
