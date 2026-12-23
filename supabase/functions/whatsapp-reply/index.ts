// @ts-nocheck (the block between the pure markers is plain JavaScript so Node can test it)
// Lets signed-in Alejo staff reply to a guest on WhatsApp from the dashboard (sql/073_whatsapp.sql).
// Flow: dashboard -> this function (checks the caller's token and that they are staff of THAT hotel, or a platform admin)
//       -> Meta's WhatsApp Cloud API -> the guest. What was sent is saved in whatsapp_messages with the staff member's name, and the
//       guest's open WhatsApp questions are marked answered (like a Telegram reply does).
// WhatsApp allows a free-form reply only within 24 hours of the guest's last message; after that only an approved template can be sent,
// so this refuses with a plain explanation instead of letting Meta reject it.
// Deployed with verify_jwt=true, but the anon key is also a valid JWT, so the staff check below is what really gates access.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const GRAPH = "https://graph.facebook.com/v23.0";
const TOKEN = Deno.env.get("WHATSAPP_TOKEN") ?? "";
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

// ---- pure:start
const WINDOW_MS = 24 * 3600 * 1000;
const clip = (v, n) => String(v ?? "").replace(/[\u0000-\u0008\u000b-\u001f]/g, " ").trim().slice(0, n);
const windowOpen = (lastGuestAt, now) => !!lastGuestAt && !isNaN(Date.parse(lastGuestAt)) && now - Date.parse(lastGuestAt) < WINDOW_MS;
const waDigits = (v) => String(v ?? "").replace(/\D/g, "");
// ---- pure:end

// Sites allowed to call this from a browser. Add the custom domain here when there is one.
const ALLOWED = (Deno.env.get("ALLOWED_ORIGINS") ?? "https://alejo-nine.vercel.app,http://127.0.0.1:8077,http://localhost:8077").split(",").map((s) => s.trim()).filter(Boolean);
const cors = (origin: string | null) => ({
  "access-control-allow-origin": ALLOWED.includes("*") ? "*" : (origin !== null && ALLOWED.includes(origin) ? origin : ALLOWED[0] ?? ""),
  "access-control-allow-methods": "POST, OPTIONS",
  "access-control-allow-headers": "authorization, apikey, content-type, x-client-info",
  "vary": "origin",
});
const json = (body: unknown, status: number, origin: string | null) =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json", ...cors(origin) } });

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const likeEsc = (s: string) => s.replace(/[\\%_]/g, "\\$&");     // an email may contain _ or %, which ilike would treat as wildcards
async function membership(email: string, hotelId: string): Promise<{ name: string; role: string } | null> {
  const [{ data: row }, { data: admin }] = await Promise.all([
    db.from("staff_users").select("name,role").eq("hotel_id", hotelId).ilike("email", likeEsc(email)).maybeSingle(),
    db.from("platform_admins").select("email").eq("email", email).maybeSingle(),
  ]);
  if (admin) return { name: row?.name || email, role: "admin" };
  return row ? { name: row.name || email, role: row.role } : null;
}

Deno.serve(async (req) => {
  const origin = req.headers.get("origin");
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors(origin) });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405, origin);

  const token = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
  const { data: auth, error: authErr } = await db.auth.getUser(token);
  const email = auth?.user?.email?.toLowerCase();
  if (authErr || !email) return json({ error: "Please sign in again." }, 401, origin);

  let body: Record<string, unknown>;
  try { body = await req.json(); } catch { return json({ error: "Send JSON." }, 400, origin); }
  const hotelId = String(body.hotel_id ?? ""), waId = waDigits(body.wa_id), text = clip(body.text, 1500);
  if (!UUID.test(hotelId) || waId.length < 7 || waId.length > 15 || !text) return json({ error: "Write a reply first." }, 400, origin);

  const staff = await membership(email, hotelId);
  if (!staff) return json({ error: "This account is not on the staff list." }, 403, origin);

  try {
    const { data: last } = await db.from("whatsapp_messages").select("at,number_id").eq("hotel_id", hotelId).eq("wa_id", waId).eq("direction", "in").order("at", { ascending: false }).limit(1).maybeSingle();
    if (!last) return json({ error: "This guest has not written to your WhatsApp number." }, 404, origin);
    if (!windowOpen(last.at, Date.now())) return json({ error: "WhatsApp only lets you reply within 24 hours of the guest's last message, and it has been longer. Call them, or wait for them to write again." }, 409, origin);
    const { data: num } = await db.from("whatsapp_numbers").select("phone_number_id,active").eq("hotel_id", hotelId).eq("phone_number_id", last.number_id ?? "").maybeSingle();
    if (!num || !num.active) return json({ error: "This hotel's WhatsApp number is not switched on." }, 409, origin);
    if (!TOKEN) { console.error("whatsapp-reply: WHATSAPP_TOKEN is not set"); return json({ error: "WhatsApp is not connected yet." }, 502, origin); }

    const r = await fetch(`${GRAPH}/${num.phone_number_id}/messages`, {
      method: "POST", headers: { "content-type": "application/json", authorization: "Bearer " + TOKEN },
      body: JSON.stringify({ messaging_product: "whatsapp", to: waId, type: "text", text: { body: text, preview_url: true } }), signal: AbortSignal.timeout(15000),
    });
    if (!r.ok) {
      const e = await r.json().catch(() => ({}));
      console.error("whatsapp send", r.status, e?.error?.code, e?.error?.message);      // never the token
      return json({ error: "WhatsApp did not accept the message. Try again, or call the guest." }, 502, origin);
    }
    const sentAt = new Date().toISOString();
    const { error: logErr } = await db.from("whatsapp_messages").insert({ hotel_id: hotelId, wa_id: waId, number_id: num.phone_number_id, direction: "out", body: text, by: staff.name || email, at: sentAt });
    if (logErr) console.error("whatsapp_messages out", logErr.message);                  // the guest has the message; only our copy is missing
    // the guest's open WhatsApp questions are answered now, as a Telegram reply does
    const { error: escErr } = await db.from("escalations").update({ status: "answered", staff_answer: text, answered_at: sentAt })
      .eq("hotel_id", hotelId).eq("status", "open").eq("caller_phone", "+" + waId).like("question", "WhatsApp: %");
    if (escErr) console.error("escalations answered", escErr.message);
    return json({ ok: true }, 200, origin);
  } catch (e) {
    console.error("whatsapp-reply failed", String(e));
    return json({ error: "Could not reach WhatsApp. Try again." }, 502, origin);
  }
});
