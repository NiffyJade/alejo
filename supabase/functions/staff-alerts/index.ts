// @ts-nocheck (the block between the pure:start and pure:end markers is plain JavaScript so Node can test it)
// Tells a hotel's staff group on Telegram when a booking is made, a guest checks in, or a guest checks out (sql/055_staff_alerts.sql).
// The database writes a line for each event and nudges this function every 30 seconds while any line is waiting. The function takes
// the waiting lines, joins the rooms of one booking into one message, sends it with THAT hotel's own bot to THAT hotel's staff group,
// and reports back. It takes no input and returns only counts, so calling it by hand does nothing but send what is already waiting.
// Plain text only, so nothing a guest typed (their name) can be read as formatting. Deployed with verify_jwt off.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

// ---- pure:start (plain JavaScript on purpose: execution/test_staff_alerts.js runs this block in Node)
const clean = (s, n) => String(s ?? "").replace(/[\u0000-\u001f\u007f]+/g, " ").replace(/\s+/g, " ").trim().slice(0, n);
const naira = (n) => "₦" + Math.round(Number(n) || 0).toString().replace(/\B(?=(\d{3})+(?!\d))/g, ",");
const DAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const day = (iso) => {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(iso || ""));
  if (!m) return "";
  return `${DAYS[new Date(Date.UTC(+m[1], +m[2] - 1, +m[3])).getUTCDay()]} ${+m[3]} ${MONTHS[+m[2] - 1]}`;
};
// the day, in the hotel's own time, that a line was written, as YYYY-MM-DD ("" when it cannot be worked out)
const localDay = (at, tz) => {
  try {
    const d = new Date(at).toLocaleDateString("en-CA", { timeZone: tz || "Africa/Lagos" });
    return /^\d{4}-\d{2}-\d{2}$/.test(d) ? d : "";
  } catch { return ""; }
};
const nightsBetween =(a, b) => Math.max(0, Math.round((Date.parse(String(b).slice(0, 10) + "T00:00:00Z") - Date.parse(String(a).slice(0, 10) + "T00:00:00Z")) / 86400000));
const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;
const SOURCE = { "walk-in": "Walk-in", phone: "Phone", "booking.com": "Booking.com", online: "Website", other: "Other" };
const stayDates = (b) => `${day(b.check_in)} to ${day(b.check_out)} (${plural(nightsBetween(b.check_in, b.check_out), "night", "nights")})`;
const roomOf = (b) => clean(b.room_type, 40) + (b.room_number ? `, room ${clean(b.room_number, 12)}` : "");

// who did it, in words a front desk would say
const who = (first, verb) => {
  const row = first.row, b = first.booking;
  if (row.by) return `${verb} by ${clean(row.by, 40)}`;
  if (b.by_login) return "";                                                 // a login that is not on the team list (Alejo support): say nothing
  if (verb === "Entered") return b.source === "phone" ? "Booked by the phone assistant" : b.source === "online" ? "Booked on the website" : "";
  return verb === "Checked in" ? "The guest tapped Check in on Telegram" : "The guest tapped Check out on Telegram";
};

// the rooms of one booking: "Standard Room, room 204" or "2 × Standard Room, 1 × Studio"
const roomsLine = (items) => {
  if (items.length === 1) return roomOf(items[0].booking);
  const counts = new Map();
  for (const i of items) counts.set(roomOf(i.booking), (counts.get(roomOf(i.booking)) || 0) + 1);
  return [...counts].map(([k, n]) => (n > 1 ? `${n} × ${k}` : k)).join(", ");
};
const datesLines = (items) => {
  const ranges = [...new Set(items.map((i) => i.booking.check_in + "|" + i.booking.check_out))];
  if (ranges.length === 1) return [stayDates(items[0].booking)];
  return items.map((i) => `• ${roomOf(i.booking)}: ${stayDates(i.booking)}`);       // rooms with their own dates
};
const sum = (items, k) => items.reduce((n, i) => n + (Number(i.booking[k]) || 0), 0);

function oneMessage(kind, items) {
  const first = items[0], b = first.booking, rooms = items.length;
  const guest = clean(b.guest, 60) || "A guest";
  const total = sum(items, "total"), paid = sum(items, "paid"), owed = Math.max(0, total - paid);
  const method = (items.map((i) => clean(i.booking.method, 20)).find(Boolean)) || "";
  const lines = [];
  if (kind === "booked") {
    const src = b.source ? (SOURCE[b.source] || clean(b.source, 20)) : "Source not recorded";
    lines.push(`🆕 New booking · ${src}${b.status === "checked_in" ? " · checked in now" : b.status === "checked_out" ? " · already checked out" : ""}`);
    lines.push(guest + (b.phone ? ` · ${clean(b.phone, 25)}` : ""));
    lines.push(roomsLine(items) + (rooms > 1 ? ` (${plural(rooms, "room", "rooms")})` : ""));
    lines.push(...datesLines(items));
    const entered = localDay(first.row.at, first.row.tz);                  // a stay written down after it began says so
    if (entered && String(b.check_in).slice(0, 10) < entered) lines.push(`⏪ Recorded late: the stay began ${day(b.check_in)}`);
    lines.push(`Total ${naira(total)} · Paid ${naira(paid)}${paid > 0 && method ? ` (${method})` : ""}${owed > 0 ? ` · Balance ${naira(owed)}` : paid > 0 ? " · Paid in full" : ""}`);
    const w = who(first, "Entered"); if (w) lines.push(w);
  } else if (kind === "checked_in") {
    lines.push("✅ Checked in");
    lines.push(`${guest} · ${roomsLine(items)}`);
    lines.push(`Until ${day(b.check_out)} (${plural(nightsBetween(b.check_in, b.check_out), "night", "nights")})`);
    if (owed > 0) lines.push(`Still to pay: ${naira(owed)}`);
    const w = who(first, "Checked in"); if (w) lines.push(w);
  } else {
    lines.push("🚪 Checked out");
    lines.push(`${guest} · ${roomsLine(items)}`);
    lines.push(datesLines(items).join("\n"));
    if (owed > 0) lines.push(`⚠️ ${naira(owed)} was not paid`);
    const w = who(first, "Checked out"); if (w) lines.push(w);
  }
  return lines.join("\n").slice(0, 3500);
}

function autoClosed(items) {
  const list = items.slice(0, 15).map((i) => {
    const b = i.booking, owed = Math.max(0, (Number(b.total) || 0) - (Number(b.paid) || 0));
    return `• ${clean(b.guest, 40) || "A guest"}, ${roomOf(b)}, left ${day(b.check_out)}${owed > 0 ? `, ${naira(owed)} not paid` : ""}`;
  });
  const more = items.length > 15 ? [`and ${items.length - 15} more`] : [];
  return [`🕛 ${plural(items.length, "stay was", "stays were")} closed automatically`, "Their check-out day had passed and nobody checked them out:", ...list, ...more].join("\n").slice(0, 3500);
}

// The guest's own confirmation (sql/060): said to the guest in the hotel's voice, never any money or internal detail.
const firstName = (n) => { const w = clean(n, 60).split(" ")[0] || ""; return w ? w[0].toUpperCase() + w.slice(1) : ""; };
function guestMessage(items) {
  const first = items[0], b = first.booking, hotel = clean(first.row.hotel_name, 60) || "the hotel", name = firstName(b.guest);
  const hello = name ? `${name}, ` : "";
  const here = b.status === "checked_in";
  const today = localDay(first.row.at, first.row.tz);
  const lines = [here ? `Welcome to ${hotel}, ${name || "dear guest"}! You are checked in. ✅` : `Hello ${hello}your booking at ${hotel} is confirmed. ✅`, ""];
  lines.push(roomsLine(items) + (items.length > 1 ? ` (${plural(items.length, "room", "rooms")})` : ""));
  const ranges = [...new Set(items.map((i) => i.booking.check_in + "|" + i.booking.check_out))];
  if (ranges.length === 1) {
    lines.push(here ? `Check-out: ${day(b.check_out)} (${plural(nightsBetween(b.check_in, b.check_out), "night", "nights")})` : `Check-in: ${day(b.check_in)}`);
    if (!here) lines.push(`Check-out: ${day(b.check_out)} (${plural(nightsBetween(b.check_in, b.check_out), "night", "nights")})`);
  } else {
    lines.push(...items.map((i) => `• ${roomOf(i.booking)}: ${stayDates(i.booking)}`));
  }
  lines.push("");
  if (here) lines.push("If you need anything during your stay, just message me here.");
  else if (today && String(b.check_in).slice(0, 10) <= today) lines.push("We look forward to seeing you. If you need anything, just message me here.");
  else lines.push("I will send you a reminder the day before you arrive. If you need anything before then, just message me here.");
  return lines.join("\n").slice(0, 3500);
}

// rows = what claim_staff_alerts() returned. Returns the messages to send and the lines whose booking no longer exists.
function compose(rows) {
  const dropped = [], bundles = new Map();
  for (const row of rows || []) {
    if (!row || !row.booking) { if (row) dropped.push(row.id); continue; }
    if (row.kind === "guest_booked" && !row.booking.guest_chat) { dropped.push(row.id); continue; }   // not on Telegram (any more): nothing to send
    const key = row.kind === "auto_closed" ? `${row.hotel_id}|auto` : `${row.hotel_id}|${row.kind}|${row.booking.group_id || row.booking_id}`;
    if (!bundles.has(key)) bundles.set(key, { hotel_id: row.hotel_id, kind: row.kind, items: [] });
    bundles.get(key).items.push({ row, booking: row.booking });
  }
  const messages = [...bundles.values()].map((x) => x.kind === "guest_booked"
    ? { hotel_id: x.hotel_id, ids: x.items.map((i) => i.row.id), to: Number(x.items[0].booking.guest_chat), text: guestMessage(x.items) }   // to the guest's own chat
    : { hotel_id: x.hotel_id, ids: x.items.map((i) => i.row.id), text: x.kind === "auto_closed" ? autoClosed(x.items) : oneMessage(x.kind, x.items) });
  messages.sort((a, b) => Math.min(...a.ids) - Math.min(...b.ids));
  return { messages, dropped };
}
// ---- pure:end

const json = (o, status = 200) => new Response(JSON.stringify(o), { status, headers: { "content-type": "application/json" } });
const report = (ids, ok, note) => db.rpc("finish_staff_alerts", { p_ids: ids, p_ok: ok, p_note: note });

Deno.serve(async () => {
  const { data, error } = await db.rpc("claim_staff_alerts");
  if (error) { console.error("claim_staff_alerts", error.message); return json({ ok: false }, 500); }
  if (!data?.length) return json({ ok: true, sent: 0 });

  const { messages, dropped } = compose(data);
  if (dropped.length) await report(dropped, true, "the booking no longer exists");

  const targets = new Map();                                 // one look-up per hotel: its staff group and its own bot
  const targetOf = async (hotelId) => {
    if (!targets.has(hotelId)) {
      const [{ data: hotel }, { data: secret }] = await Promise.all([
        db.from("hotels").select("staff_chat_id").eq("id", hotelId).maybeSingle(),
        db.from("hotel_secrets").select("telegram_bot_token").eq("hotel_id", hotelId).maybeSingle(),
      ]);
      targets.set(hotelId, { chat: hotel?.staff_chat_id, token: secret?.telegram_bot_token });
    }
    return targets.get(hotelId);
  };

  let sent = 0, failed = 0;
  for (const m of messages) {
    const t = await targetOf(m.hotel_id);
    const chat = m.to || t.chat;                             // a guest message goes to the guest; everything else to the staff group
    if (!chat || !t.token) { await report(m.ids, true, m.to ? "this hotel has no bot" : "this hotel has no staff group or bot"); continue; }
    try {
      const r = await fetch(`https://api.telegram.org/bot${t.token}/sendMessage`, {
        method: "POST", headers: { "content-type": "application/json" },
        body: JSON.stringify({ chat_id: chat, text: m.text, disable_web_page_preview: true }), signal: AbortSignal.timeout(8000),
      });
      if (r.ok) { sent += 1; await report(m.ids, true, null); }
      else if (m.to && (r.status === 400 || r.status === 403)) { await report(m.ids, true, "the guest cannot be messaged (Telegram answered " + r.status + ")"); }   // blocked the bot: never retry
      else { failed += 1; await report(m.ids, false, "Telegram answered " + r.status); }
    } catch {                                                // never log the address: it holds the bot token
      failed += 1; await report(m.ids, false, "could not reach Telegram");
    }
  }
  return json({ ok: true, sent, failed });
});
