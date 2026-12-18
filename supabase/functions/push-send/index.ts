// @ts-nocheck (the block between the pure:start and pure:end markers is plain JavaScript so Node can test it)
// Sends the waiting push notifications to staff phones and computers (sql/062_push_notifications.sql). The database nudges this
// function while a line is waiting. It takes no input and returns only counts, so calling it by hand does nothing but send what is
// already waiting. Deployed with verify_jwt off. The VAPID keys are filled in from .env at deploy time (__ENV:...__).
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
webpush.setVapidDetails("https://alejo-nine.vercel.app", "__ENV:VAPID_PUBLIC_KEY__", "__ENV:VAPID_PRIVATE_KEY__");

// ---- pure:start (plain JavaScript on purpose: execution/test_push_send.js runs this block in Node)
const clean = (s, n) => String(s ?? "").replace(/[\u0000-\u001f\u007f]+/g, " ").replace(/\s+/g, " ").trim().slice(0, n);
const DAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const day = (iso) => {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(iso || ""));
  return m ? `${DAYS[new Date(Date.UTC(+m[1], +m[2] - 1, +m[3])).getUTCDay()]} ${+m[3]} ${MONTHS[+m[2] - 1]}` : "";
};
const HEADS = { booked: "New booking", checked_in: "Checked in", checked_out: "Checked out", overdue: "⏰ Past checkout time" };
const SOURCE = { "walk-in": "Walk-in", phone: "Phone", "booking.com": "Booking.com", online: "Website", telegram: "Telegram" };

// the rooms of one booking: "Standard Room, room 204" or "3 rooms"
const rooms = (items) => items.length > 1 ? `${items.length} rooms`
  : clean(items[0].booking.room_type, 40) + (items[0].booking.room_number ? `, room ${clean(items[0].booking.room_number, 12)}` : "");

function bookingNote(sub, items) {
  const b = items[0].booking, src = sub === "booked" && SOURCE[b.source];
  const when = sub === "booked" ? `${day(b.check_in)} to ${day(b.check_out)}` : sub === "checked_in" ? `until ${day(b.check_out)}`
    : sub === "overdue" ? "still checked in" : "";
  return {
    title: HEADS[sub] + (src ? ` · ${src}` : ""),
    body: [clean(b.guest, 60) || "A guest", rooms(items), when].filter(Boolean).join(" · "),
    url: "/app/bookings.html",
    tag: `${sub}:${b.group_id || items[0].booking_id}`,
  };
}

// lines = what claim_push_events() returned. Rooms of one booking become one notification.
function compose(events) {
  const notes = [], groups = new Map(), dropped = [];
  for (const e of events || []) {
    if (e.kind === "booking") {
      if (!e.booking || !HEADS[e.sub]) { dropped.push(e.id); continue; }
      const key = `${e.hotel_id}|${e.sub}|${e.booking.group_id || e.booking_id}`;
      if (!groups.has(key)) {
        const note = { ids: [], hotel_id: e.hotel_id, kind: "booking", sub: e.sub, actor: e.actor, items: [] };
        groups.set(key, note); notes.push(note);
      }
      groups.get(key).ids.push(e.id);
      groups.get(key).items.push(e);
    } else {
      notes.push({ ids: [e.id], hotel_id: e.hotel_id, kind: e.kind, actor: e.actor, managers: !!e.managers, target: e.target,
        payload: { title: clean(e.title, 80) || "Alejo", body: clean(e.body, 180), url: e.url || "/app/index.html", tag: `${e.kind}:${e.id}` } });
    }
  }
  for (const n of groups.values()) { n.payload = bookingNote(n.sub, n.items); delete n.items; }
  return { notes, dropped };
}

// which devices get a notification: that hotel's, that asked for this kind, not the person who did it
function devicesFor(note, subs) {
  return (subs || []).filter((s) => {
    if (s.hotel_id !== note.hotel_id) return false;
    if (note.kind === "test") return s.id === note.target;
    if (!(s.kinds || []).includes(note.kind)) return false;
    if (note.managers && !s.manager) return false;
    return !note.actor || String(note.actor).toLowerCase() !== String(s.email).toLowerCase();
  });
}
const forDevice = (note, sub) => sub.hotel_name ? { ...note.payload, title: `${clean(sub.hotel_name, 40)}: ${note.payload.title}` } : note.payload;
// ---- pure:end

const json = (o, status = 200) => new Response(JSON.stringify(o), { status, headers: { "content-type": "application/json" } });

Deno.serve(async () => {
  const { data, error } = await db.rpc("claim_push_events");
  if (error) { console.error("claim_push_events", error.message); return json({ ok: false }, 500); }
  if (!data?.events?.length) return json({ ok: true, sent: 0 });

  const { notes, dropped } = compose(data.events);
  const done = [...dropped], gone = new Set();
  let sent = 0, failed = 0;
  for (const note of notes) {
    await Promise.all(devicesFor(note, data.subs).map(async (s) => {
      try {
        await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
          JSON.stringify(forDevice(note, s)), { TTL: 3600, urgency: "high", timeout: 8000 });
        sent += 1;
      } catch (e) {
        if (e?.statusCode === 404 || e?.statusCode === 410) gone.add(s.id);        // the device switched it off or was wiped
        else { failed += 1; console.error("push", e?.statusCode || e?.message); }   // never log the address: it is the device's key
      }
    }));
    done.push(...note.ids);
  }
  const { error: e2 } = await db.rpc("finish_push_events", { p_ids: done, p_gone: [...gone] });
  if (e2) console.error("finish_push_events", e2.message);
  return json({ ok: true, sent, failed, gone: gone.size });
});
