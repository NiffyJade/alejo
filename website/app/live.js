/* Alejo dashboard: live mode.
   Signed out, the dashboard shows sample data (the public demo). Signed in, this file replaces window.FD, FD_KB and FD_FACTS with the
   hotel's real rows from Supabase and gives app.js the write calls it needs. It uses only the public anon key plus the signed-in user's
   token; row-level security (sql/004_dashboard_access.sql) lets only listed staff read or write. window.AlejoReady resolves when
   the data is in, and app.js waits for it. */
(function () {
  'use strict';
  if (window.AlejoBoot) window.AlejoBoot.fill();                      // signed in: grey outlines instead of the sample hotel while the rows load (boot.js)
  const SB = 'https://uavlejanscnsvjdxfslh.supabase.co';
  const ANON = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InVhdmxlamFuc2Nuc3ZqZHhmc2xoIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTMwMDcyODUsImV4cCI6MjEwODU4MzI4NX0.wDbPMD4BHF9ZpkgTwyAub-pyYQgsY93FSdQaUNlrJRA';                                  // public by design
  const KEY = 'alejo_auth';
  const HKEY = 'alejo_hotel';                                        // which hotel this browser last looked at
  let TZ = 'Africa/Lagos';                                           // replaced by the hotel's own timezone once the hotel is known
  let HOTEL = null, HOTELS = [];                                     // the hotel on screen, and every hotel this account may open
  const hq = (path) => path + (path.includes('?') ? '&' : '?') + 'hotel_id=eq.' + HOTEL.id;     // every read and change names its hotel

  /* ---------- session ---------- */
  // The sign-in lives in this tab's session storage, so closing the tab or the browser signs the person out; reloading and moving between
  // dashboard pages keep it. The one exception: an OWNER who ticks "Keep me signed in" on the sign-in page has it kept in local storage
  // (KEEP) until they sign out. (An older version kept everyone's under KEY in local storage: that copy is deleted.)
  // The installed app on a phone or tablet (window.AlejoPhoneApp, set by boot.js) keeps EVERYONE's until they sign out, under APP, which
  // a browser never reads: on the same phone the website keeps the rule above.
  const KEEP = 'alejo_keep', WANT = 'alejo_keep_wanted', APP = 'alejo_app';
  const inApp = !!window.AlejoPhoneApp;
  try { localStorage.removeItem(KEY); } catch (e) { /* private mode */ }
  const read = (s, k) => { try { return JSON.parse(s().getItem(k) || 'null'); } catch (e) { return null; } };
  const tab = () => sessionStorage, device = () => localStorage;
  const appCopy = () => (inApp ? read(device, APP) : null);
  const store = {
    get() { return read(tab, KEY) || appCopy() || read(device, KEEP); },
    set(v) {                                                          // written back where it came from; a new one in the app stays on the device
      try {
        if (!read(tab, KEY) && !appCopy() && read(device, KEEP)) localStorage.setItem(KEEP, JSON.stringify(v));
        else if (inApp) { localStorage.setItem(APP, JSON.stringify(v)); sessionStorage.removeItem(KEY); }
        else sessionStorage.setItem(KEY, JSON.stringify(v));
      } catch (e) { /* private mode */ }
    },
    clear() { try { sessionStorage.removeItem(KEY); sessionStorage.removeItem(WANT); localStorage.removeItem(KEEP); if (inApp) localStorage.removeItem(APP); } catch (e) { /* ignore */ } },
    // once the account's role is known: an owner who asked stays signed in; anyone else is only signed in for this tab
    settle(role, hotels) {
      try {
        const mine = read(tab, KEY), kept = read(device, KEEP);
        if (role === 'owner' && mine && sessionStorage.getItem(WANT)) { localStorage.setItem(KEEP, JSON.stringify(mine)); sessionStorage.removeItem(KEY); }
        else if (kept && !mine && !appCopy() && role !== 'owner' && hotels === 1) {          // no longer the owner
          if (inApp) localStorage.setItem(APP, JSON.stringify(kept)); else sessionStorage.setItem(KEY, JSON.stringify(kept));
          localStorage.removeItem(KEEP);
        }
        sessionStorage.removeItem(WANT);
      } catch (e) { /* private mode */ }
    },
  };
  // Could trying again help? No network, a dropped connection, or the server having a bad moment: yes. A refusal (wrong password,
  // not on the staff list, no permission): no.
  const retryable = (e) => !!e && (e.name === 'TypeError' || e.name === 'AbortError' || e.status >= 500 || e.status === 408 || e.status === 429
    || /failed to fetch|networkerror|load failed|network request failed/i.test(String(e.message)));
  const httpError = (msg, status) => { const e = new Error(msg); e.status = status; return e; };
  // wait before trying again: 2 s, 4 s, 8 s ... at most 30 s, or at once when the connection comes back; the loading screen says which
  const pause = (ms) => {
    if (window.AlejoBoot) window.AlejoBoot.waiting(navigator.onLine === false ? 'No internet. Waiting to reconnect' : 'Still connecting. Trying again');
    return new Promise((res) => { const t = setTimeout(res, ms); window.addEventListener('online', () => { clearTimeout(t); res(); }, { once: true }); })
      .then(() => { if (window.AlejoBoot) window.AlejoBoot.waiting('Loading your hotel'); });
  };
  // a page's first load: keep trying through network problems (the loading screen stays up), give up only on a real refusal
  const keepTrying = async (fn) => { for (let ms = 2000; ; ms = Math.min(ms * 2, 30000)) { try { return await fn(); } catch (e) { if (!retryable(e)) throw e; await pause(ms); } } };
  const authCall = async (grant, body) => {
    const r = await fetch(SB + '/auth/v1/token?grant_type=' + grant, { method: 'POST', headers: { apikey: ANON, 'content-type': 'application/json' }, body: JSON.stringify(body) });
    const j = await r.json().catch(() => ({}));
    if (!r.ok) throw httpError(j.error_description || j.msg || 'Sign-in failed.', r.status);
    return { access: j.access_token, refresh: j.refresh_token, exp: Date.now() + (j.expires_in || 3600) * 1000 };
  };
  const token = async () => {
    let a = store.get();
    if (!a) throw new Error('signed-out');
    if (a.exp - Date.now() < 60000) {
      try { a = await authCall('refresh_token', { refresh_token: a.refresh }); store.set(a); }
      catch (e) { if (retryable(e)) throw e; store.clear(); throw new Error('signed-out'); }   // offline: keep the sign-in and try again later
    }
    return a.access;
  };
  const rest = async (path, opts) => {
    const t = await token();
    const r = await fetch(SB + '/rest/v1/' + path, Object.assign({}, opts, { headers: Object.assign({ apikey: ANON, authorization: 'Bearer ' + t, 'content-type': 'application/json' }, (opts || {}).headers) }));
    if (!r.ok) { const j = await r.json().catch(() => ({})); throw httpError(j.message || 'Request failed (' + r.status + ').', r.status); }
    return r.status === 204 ? null : r.json().catch(() => null);
  };

  const emailOf = (jwt) => { try { return JSON.parse(atob(jwt.split('.')[1].replace(/-/g, '+').replace(/_/g, '/'))).email.toLowerCase(); } catch (e) { return ''; } };
  const chooseHotel = async () => {                                   // staff see their own hotel(s); a platform admin sees all of them
    HOTELS = await rest('hotels?select=id,slug,name,timezone,staff_chat_id,bot_username&order=name');
    if (!HOTELS || !HOTELS.length) throw new Error('This account is not on the staff list.');
    let want = null; try { want = localStorage.getItem(HKEY); } catch (e) { /* private mode */ }
    HOTEL = HOTELS.find((h) => h.id === want) || HOTELS[0];
    TZ = HOTEL.timezone || TZ;
  };
  const loadMe = async () => {
    const email = emailOf(await token());
    const rows = await rest('staff_users?select=name,email,role&hotel_id=eq.' + HOTEL.id + '&email=eq.' + encodeURIComponent(email) + '&limit=1');
    if (rows && rows.length) return rows[0];
    if ((await rest('rpc/is_platform_admin', { method: 'POST', body: '{}' })) === true) return { name: email.split('@')[0], email, role: 'admin' };   // Alejo's own admin looking after a hotel
    throw new Error('This account is not on the staff list.');
  };
  const fetchRows = async () => {
    const soft = (p) => p.catch(() => []);                          // the services tables arrive with sql/025: until then the dashboard simply shows none
    const [guests, bookings, escalations, messages, rooms, kb, settings, payments, blocks, services, svcBookings, svcPays, names, waMsgs] = await Promise.all([
      rest(hq('guests?select=id,name,phone,telegram_chat_id&limit=1000')),
      rest(hq('bookings?select=*&order=check_in.desc&limit=1000')),
      rest(hq('escalations?select=*&order=created_at.desc&limit=500')),
      rest(hq('messages?select=guest_id,direction,text,created_at&guest_id=not.is.null&order=created_at.desc&limit=1000')),   // people who have not booked yet are counted on the Enquiries page, not shown as conversations
      rest(hq('room_types?select=name,nightly_rate,total_rooms,active,description,room_numbers')),
      rest(hq('knowledge_entries?select=id,category,question,answer,source&limit=1000')),
      rest(hq('hotel_settings?select=key,value&limit=500')),
      rest(hq('booking_payments?select=id,booking_id,amount,method,note,recorded_by,batch_id,created_at&order=created_at.asc&limit=5000')),
      rest(hq('room_blocks?select=*&order=start_date.asc&limit=500')),
      soft(rest(hq('hotel_services?select=id,name,price,unit,exclusive,active,sort,notes&order=sort.asc,name.asc&limit=200'))),
      soft(rest(hq('service_bookings?select=*&order=starts_on.desc&limit=1000'))),
      soft(rest(hq('service_payments?select=id,booking_id,amount,method,note,recorded_by,created_at&order=created_at.asc&limit=5000'))),
      rest('rpc/staff_names', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id }) }).catch(() => ({})),   // people are shown by name, not email (sql/047)
      soft(rest(hq('whatsapp_messages?select=wa_id,direction,body,at,name,by&order=at.desc&limit=2000'))),   // the WhatsApp chats (sql/073): until it is run, none
    ]);
    return { guests, bookings, escalations, messages, rooms, kb, settings, payments, blocks, services, svcBookings, svcPays, names, waMsgs };
  };

    /* ---------- the hotel's own time ---------- */
  const parts = (d) => Object.fromEntries(new Intl.DateTimeFormat('en-GB', { timeZone: TZ, year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' }).formatToParts(d).map((p) => [p.type, p.value]));
  const dayOf = (d) => { const p = parts(d); return p.year + '-' + p.month + '-' + p.day; };
  const clock = (d) => { const p = parts(d); return p.hour + ':' + p.minute; };      // 24-hour, for working out (overdue)
  const shown = (d) => { const p = parts(d), h = Number(p.hour); return (h % 12 || 12) + ':' + p.minute + (h < 12 ? ' AM' : ' PM'); };   // what people read
  const stamp = (iso) => { const d = new Date(iso), today = dayOf(new Date()); return dayOf(d) === today ? shown(d) : new Intl.DateTimeFormat('en-GB', { timeZone: TZ, day: 'numeric', month: 'short' }).format(d) + ', ' + shown(d); };
  const ago = (iso) => { const m = Math.max(0, Math.round((Date.now() - new Date(iso).getTime()) / 60000)); return m < 60 ? Math.max(1, m) + ' min' : m < 1440 ? Math.round(m / 60) + ' h' : Math.round(m / 1440) + ' d'; };
  const nowInfo = () => { const d = new Date(); return { date: dayOf(d), time: clock(d), label: new Intl.DateTimeFormat('en-GB', { timeZone: TZ, weekday: 'short', day: 'numeric', month: 'short' }).format(d) + ', ' + shown(d) }; };

  /* ---------- rows -> the shapes the screens already use ---------- */
  const hue = (s) => { let h = 0; for (const c of String(s)) h = (h * 31 + c.charCodeAt(0)) % 360; return h; };
  const dayNum = (s) => Date.UTC(+s.slice(0, 4), +s.slice(5, 7) - 1, +s.slice(8, 10)) / 86400000;
  const KEYS = (text) => [...new Set((String(text).match(/\[\[(\w+)\]\]/g) || []).map((m) => m.slice(2, -2)))];

  const build = (rows) => {
    const FD = window.FD;
    const RATES = Object.fromEntries(rows.rooms.map((r) => [r.name, Number(r.nightly_rate) || 0]));
    const guests = Object.fromEntries(rows.guests.map((g) => [g.id, g]));

    const SRC = { telegram: 'Telegram', phone: 'Phone', 'walk-in': 'Walk-in', 'booking.com': 'Booking.com', online: 'Online', other: 'Other' };
    const HOW = (b) => ({ 'walk-in': 'at the desk', 'booking.com': 'on Booking.com', online: 'online', other: 'by staff' }[b.source] || 'by phone');
    const nameOf = (who) => (String(who || '').includes('@') ? (rows.names || {})[String(who).toLowerCase()] || 'Staff member' : who || '');
    const paidBy = {};
    (rows.payments || []).forEach((p) => { (paidBy[p.booking_id] = paidBy[p.booking_id] || []).push({ id: p.id, amount: Number(p.amount), method: p.method || '', note: p.note || '', at: p.created_at, by: p.recorded_by || '', batch: p.batch_id || '', day: dayOf(new Date(p.created_at)) }); });
    const bookings = rows.bookings.filter((b) => b.status !== 'cancelled' && guests[b.guest_id]).map((b) => {
      const g = guests[b.guest_id];
      // 4 = checked out (guest tapped Check out, or the scheduler closed the stay); 5 = thanked. A checked-out guest is no longer in house.
      const stage = b.thanks_sent_at ? 5 : b.status === 'checked_out' ? 4 : b.checkout_reminder_sent_at ? 3 : b.checked_in_at ? 2 : b.reminder_sent_at ? 1 : 0;
      const when = [b.thanks_sent_at && ['Thank-you sent', b.thanks_sent_at], b.status === 'checked_out' && ['Checked out', b.checked_out_at || b.created_at], b.checkout_reminder_sent_at && ['Checkout reminder', b.checkout_reminder_sent_at], b.checked_in_at && ['Checked in', b.checked_in_at], b.reminder_sent_at && ['Reminder sent', b.reminder_sent_at], ['Booked', b.created_at]].find(Boolean);
      const nights = dayNum(b.check_out) - dayNum(b.check_in);
      const pays = paidBy[b.id] || [];
      return { id: b.id, ref: b.id.slice(0, 8).toUpperCase(), code: String(b.stay_code || ''), guest: g.name, guestId: g.id, room: b.room_number || 'not assigned', type: b.room_type || 'Room', in: b.check_in, out: b.check_out,
        groupId: b.group_id || '', agreedRate: b.agreed_rate == null ? null : Number(b.agreed_rate),   // rooms booked together, and a fixed price a night (sql/045)
        webPay: b.web_pay || '', webRef: b.web_ref || '', webProof: b.web_proof || '',   // what the hotel's website said about payment (sql/044)
        created: b.created_at, bookedAt: b.created_at ? stamp(b.created_at) : '', bookedDay: b.created_at ? dayOf(new Date(b.created_at)) : '', phone: g.phone || '',src: SRC[b.source] || (g.telegram_chat_id ? 'Telegram' : 'Phone'), source: b.source || '', status: b.status, rating: b.rating || null, roomNo: b.room_number || '',
        payments: pays, paid: pays.reduce((s, p) => s + p.amount, 0), stage, note: when[0] + ' ' + stamp(when[1]), linked: !!g.telegram_chat_id, hue: hue(g.name), nights,
        listRate: b.nightly_rate != null ? Number(b.nightly_rate) : (RATES[b.room_type] || 0), discount: Number(b.discount_percent) || 0, discountReason: b.discount_reason || '', discountBy: nameOf(b.discount_by), bookedBy: nameOf(b.created_by),
        rate: b.net_rate != null ? Number(b.net_rate) : b.nightly_rate != null ? Number(b.nightly_rate) : (RATES[b.room_type] || 0),
        total: Math.round(nights * (b.net_rate != null ? Number(b.net_rate) : b.nightly_rate != null ? Number(b.nightly_rate) : (RATES[b.room_type] || 0)) * 100) / 100 };   // the price it was booked at (sql/029); older rows fall back to today's rate
    });
    const byGuest = {};
    bookings.forEach((b) => { if (!byGuest[b.guest] || b.in > byGuest[b.guest].in) byGuest[b.guest] = b; });
    const fallback = (name) => ({ ref: 'no booking', type: 'Room', room: 'not assigned', in: dayOf(new Date()), out: dayOf(new Date()), nights: 0, total: 0, stage: 0, note: '', hue: hue(name), src: 'Telegram', linked: true });

    const byG = {};
    const put = (gid, ev) => { (byG[gid] = byG[gid] || []).push(ev); };
    rows.messages.forEach((m) => { if (m.guest_id && !/^Update from our team: /.test(m.text)) put(m.guest_id, { at: m.created_at, r: m.direction === 'in' ? 'guest' : 'ai', x: m.text }); });
    const saved = new Set(rows.kb.map((k) => k.id));                // answers staff chose to keep for future guests
    rows.escalations.forEach((e) => {
      if (!e.guest_id) return;
      if (e.category === 'unpaid') {                               // checked out automatically while still owing (sql/071): money to collect, not a question
        put(e.guest_id, { at: e.created_at, r: 'note', x: e.question });
        if (e.status === 'answered') put(e.guest_id, { at: e.answered_at || e.created_at, r: 'note', x: 'Settled.' });
        return;
      }
      put(e.guest_id, { at: e.created_at, r: 'note', x: e.kind && e.kind !== 'question' ? 'Logged as a ' + (e.category ? e.category + ' ' : '') + e.kind + '. Alert sent to the staff group.' : e.status === 'open' ? 'Not in your facts, so the AI held it instead of guessing. Sent to staff, waiting for a reply.' : 'Sent to staff.' });
      if (e.status === 'answered' && e.staff_answer) put(e.guest_id, { at: e.answered_at || e.created_at, r: 'staff', by: 'Staff', x: e.staff_answer });
      if (e.status === 'answered' && e.staff_answer && saved.has('staff-' + e.id)) put(e.guest_id, { at: new Date(new Date(e.answered_at || e.created_at).getTime() + 1).toISOString(), r: 'note', x: 'Saved to Facts as an answer for next time.' });
    });
    const conversations = [];
    Object.keys(byG).forEach((gid) => {
      const g = guests[gid]; if (!g) return;
      const evs = byG[gid].sort((a, b) => new Date(a.at) - new Date(b.at));
      const open = rows.escalations.filter((e) => e.guest_id === gid && e.status === 'open').sort((a, b) => new Date(b.created_at) - new Date(a.created_at));
      const lastGuest = [...evs].reverse().find((e) => e.r === 'guest');
      // a question a person answered counts as resolved, and how long it took is what the Today screen reports
      const solved = rows.escalations.filter((e) => e.guest_id === gid && e.status === 'answered' && e.answered_at).sort((a, b) => new Date(b.answered_at) - new Date(a.answered_at))[0];
      const waitMin = open.length ? Math.max(0, Math.round((Date.now() - new Date(open[open.length - 1].created_at).getTime()) / 60000)) : null;
      const rankK = { emergency: 3, complaint: 2, request: 1, question: 0 }, top = (list) => list.slice().sort((a, b) => (rankK[b.kind] || 0) - (rankK[a.kind] || 0))[0];
      const svcRow = open.length ? top(open) : solved;
      const owner = (open.find((e) => e.assigned_to) || {}).assigned_to || null, chased = open.reduce((n, e) => n + (e.chase_count || 0), 0);
      const kindWhy = { emergency: 'Danger words were used. Staff were alerted at once.', complaint: 'A complaint needs a person. Staff were alerted.', request: 'A request needs a person. Staff were alerted.' };
      const resolvedIn = solved ? Math.max(1, Math.round((new Date(solved.answered_at) - new Date(solved.created_at)) / 60000)) : null;
      const asked = open.filter((e) => e.category !== 'unpaid'), owes = open.length > 0 && !asked.length;   // only money is waiting: nothing to reply to
      conversations.push({ id: gid, money: owes, chased, guest: g.name, ch: g.telegram_chat_id ? 'Telegram' : 'Phone', ago: open.length ? ago(open[open.length - 1].created_at) : ago(evs[evs.length - 1].at), waitMins: waitMin, kind: (svcRow && svcRow.kind) || 'question', category: (svcRow && svcRow.category) || null, unread: open.length > 0, status: open.length ? 'needs' : solved ? 'done' : 'ai', resolvedIn,
        topic: owes ? open[0].question.slice(0, 70) : asked.length ? 'Asked: ' + asked[0].question.slice(0, 70) : lastGuest ? lastGuest.x.slice(0, 70) : 'Conversation', lang: '', suggest: '',
        owner, why: owes ? 'They have been checked out. Collect the balance and record the payment, or press Resolve.' : open.length ? (kindWhy[svcRow.kind] || 'Not in your facts, so the AI held it instead of guessing.') : '', escId: asked.length ? asked[0].id : null, escIds: open.map((e) => e.id),
        msgs: evs.map((e) => ({ r: e.r, t: stamp(e.at), x: e.x, by: e.by })), last: evs[evs.length - 1].at });
    });
    // a phone caller's, or a website visitor's, requests: no Telegram chat, closed here with Resolve after the call-back.
    // The same person asking twice (same number, same way) is one conversation and one call-back, not two rows.
    const loose = new Map();
    rows.escalations.filter((e) => !e.guest_id).forEach((e) => {
      // the website chat saves "Website chat: " in front of the question (web-guest), WhatsApp saves "WhatsApp: " (whatsapp-webhook); anything else is a phone call
      const via = /^Website chat: /.test(e.question || '') ? 'Website' : /^WhatsApp: /.test(e.question || '') ? 'WhatsApp' : 'Phone', web = via !== 'Phone', digits = String(e.caller_phone || '').replace(/\D/g, '').replace(/^234/, '0');   // 0803... and +234 803... are one number
      const key = via + ':' + (digits || e.id) + ':' + (e.status === 'open' ? 'open' : 'done');
      if (!loose.has(key)) loose.set(key, { web, via, digits, list: [] });
      loose.get(key).list.push(e);
    });
    const rankE = { emergency: 3, complaint: 2, request: 1, question: 0 };
    // WhatsApp: one conversation per guest number with the whole chat (guest, AI, staff), not one row per question; the guest's open
    // questions are its "needs you". A number with escalations but no saved chat (older than 30 days) falls back to the rows below.
    const waDigits = (v) => String(v || '').replace(/\D/g, '').replace(/^234/, '0');
    const waChats = new Map(), waEsc = new Map();
    (rows.waMsgs || []).forEach((m) => { const k = waDigits(m.wa_id); if (!waChats.has(k)) waChats.set(k, []); waChats.get(k).push(m); });
    loose.forEach(({ via, digits, list }) => { if (via === 'WhatsApp' && waChats.has(digits)) { if (!waEsc.has(digits)) waEsc.set(digits, []); waEsc.get(digits).push(...list); } });
    waChats.forEach((chat, digits) => {
      chat.sort((x, y) => new Date(x.at) - new Date(y.at));
      const esc = (waEsc.get(digits) || []).sort((x, y) => new Date(x.created_at) - new Date(y.created_at)), open = esc.filter((x) => x.status === 'open');
      const lastIn = chat.filter((m) => m.direction === 'in').slice(-1)[0], lastMsg = chat[chat.length - 1], waId = (lastIn || lastMsg).wa_id, phone = '+' + waId;
      const who = (lastIn && lastIn.name) || [...esc].reverse().map((x) => x.caller_name).find(Boolean) || '';
      const top = open.slice().sort((x, y) => (rankE[y.kind] || 0) - (rankE[x.kind] || 0))[0];
      const items = chat.map((m) => ({ at: m.at, r: m.direction === 'in' ? 'guest' : m.by ? 'staff' : 'ai', by: m.by || '', x: m.body }));
      esc.forEach((x) => { items.push({ at: x.created_at, r: 'note', x: 'Passed to the front desk as a ' + (x.category ? x.category + ' ' : '') + (x.kind || 'question') + '. Alert sent to the staff group.' }); if (x.status !== 'open' && x.answered_at) items.push({ at: x.answered_at, r: 'note', x: 'Resolved by staff.' }); });
      items.sort((x, y) => new Date(x.at) - new Date(y.at));
      const lastAt = lastMsg.at, firstOpen = open[0];
      conversations.push({ id: 'wa-' + digits, wa: waId, callback: true, guest: who || phone, ch: 'WhatsApp', phone, ago: ago(open.length ? firstOpen.created_at : lastAt),
        waOpen: !!lastIn && Date.now() - new Date(lastIn.at).getTime() < 24 * 3600 * 1000,   // WhatsApp lets us reply freely for 24 hours after the guest's last message
        waitMins: open.length ? Math.max(0, Math.round((Date.now() - new Date(firstOpen.created_at).getTime()) / 60000)) : null,
        kind: top ? (top.kind || 'question') : 'question', category: top ? top.category || null : null, owner: (open.find((x) => x.assigned_to) || {}).assigned_to || null,
        unread: open.length > 0, status: open.length ? 'needs' : 'ai', resolvedIn: null,
        topic: String((lastIn || lastMsg).body || '').slice(0, 70), lang: '', suggest: '',   // the channel is shown beside it
        why: open.length ? 'Reply to them here on WhatsApp, or call ' + phone + '. Replying resolves it.' : '', escId: null, escIds: open.map((x) => x.id),
        msgs: items.map((x) => ({ r: x.r, t: stamp(x.at), x: x.x, by: x.by })), last: lastAt });
    });
    loose.forEach(({ web, via, digits, list }) => {
      if (via === 'WhatsApp' && waChats.has(digits)) return;                                      // shown above
      list.sort((x, y) => new Date(x.created_at) - new Date(y.created_at));
      const first = list[0], newest = list[list.length - 1], isOpen = first.status === 'open', many = list.length > 1;
      const top = list.slice().sort((x, y) => (rankE[y.kind] || 0) - (rankE[x.kind] || 0))[0], lastDone = list.filter((x) => x.answered_at).slice(-1)[0];
      const at = isOpen ? first.created_at : ((lastDone || newest).answered_at || newest.created_at), who = [...list].reverse().map((x) => x.caller_name).find(Boolean), phone = [...list].reverse().map((x) => x.caller_phone).find(Boolean) || '';
      const textOf = (x) => (web ? String(x.question || '').replace(/^(Website chat|WhatsApp): /, '') : x.question), kindOf = (x) => x.kind || 'question';
      const msgs = [{ r: 'note', t: stamp(first.created_at), x: (via === 'Website' ? 'Website chat' : via === 'WhatsApp' ? 'WhatsApp message' : 'Phone call') + (phone ? ' from ' + phone : '') + '.' }];
      list.forEach((x) => { msgs.push({ r: 'guest', t: stamp(x.created_at), x: textOf(x) }, { r: 'note', t: stamp(x.created_at), x: 'Logged as a ' + (x.category ? x.category + ' ' : '') + kindOf(x) + '. Alert sent to the staff group.' }); });
      if (!isOpen) msgs.push({ r: 'note', t: stamp(at), x: 'Resolved by staff.' });
      conversations.push({ id: 'esc-' + first.id, callback: true, guest: who || (via === 'Website' ? 'Website visitor' : via === 'WhatsApp' ? 'WhatsApp guest' : 'Phone caller'), ch: via, phone, ago: ago(isOpen ? first.created_at : at), waitMins: isOpen ? Math.max(0, Math.round((Date.now() - new Date(first.created_at).getTime()) / 60000)) : null,
        kind: kindOf(top), category: top.category || null, owner: (list.find((x) => x.assigned_to) || {}).assigned_to || null, unread: isOpen, status: isOpen ? 'needs' : 'done',
        resolvedIn: !isOpen && lastDone ? Math.max(1, Math.round((new Date(lastDone.answered_at) - new Date(lastDone.created_at)) / 60000)) : null,
        topic: (kindOf(top) !== 'question' ? (via === 'Website' ? 'Website chat: ' : via === 'WhatsApp' ? 'WhatsApp: ' : 'Phone: ') : via === 'Website' ? 'Asked on the website chat: ' : via === 'WhatsApp' ? 'Asked on WhatsApp: ' : 'Asked by phone: ') + textOf(top).slice(0, 70) + (many ? ' (and ' + (list.length - 1) + ' more)' : ''), lang: '', suggest: '',
        why: isOpen ? (via === 'WhatsApp' ? 'Reply to them on WhatsApp' : 'Call them back') + (phone ? ' on ' + phone : '') + (via === 'Website' ? ' (they left it in the website chat)' : '') + ', then press Resolve.' + (many ? ' One call answers all ' + list.length + ' questions.' : '') : '', escId: null, escIds: isOpen ? list.map((x) => x.id) : [],
        msgs, last: isOpen ? newest.created_at : at });
    });
    bookings.filter((b) => !b.linked && !byG[b.guestId] && b.stage < 4).forEach((b) => conversations.push({ id: b.guestId, guest: b.guest, ch: 'Phone', ago: ago(b.created || new Date().toISOString()), unread: false, status: 'waiting',
      topic: 'Booked ' + HOW(b) + ', not on Telegram yet', lang: '', suggest: '', why: '', escId: null, escIds: [],
      msgs: [{ r: 'note', t: '', x: 'Booked ' + HOW(b) + '. Reference ' + b.ref + '. Waiting for the guest to open Telegram and share their number.' }], last: '1970-01-01' }));
    conversations.sort((a, b) => (b.status === 'needs') - (a.status === 'needs') || new Date(b.last) - new Date(a.last));
    conversations.forEach((c) => { if (!byGuest[c.guest]) byGuest[c.guest] = fallback(c.guest); });

    const settings = Object.fromEntries(rows.settings.filter((s) => s.value).map((s) => [s.key, s.value]));
    const kb = rows.kb.map((e) => ({ id: e.id, c: e.category, q: e.question, a: e.answer, k: KEYS(e.answer), s: e.source === 'staff' ? 'staff' : 'seed' }));

    Object.assign(FD, { NOW: nowInfo(), RATES, bookings, byGuest, conversations, staff: [],
      roomTypes: rows.rooms.filter((r) => r.active !== false).map((r) => ({ name: r.name, rate: Number(r.nightly_rate) || 0, total: r.total_rooms, numbers: r.room_numbers || [] })),
      roomTypesAll: rows.rooms.map((r) => ({ name: r.name, rate: Number(r.nightly_rate) || 0, total: r.total_rooms, active: r.active !== false, description: r.description || '' }))
        .sort((a, b) => a.rate - b.rate || a.name.localeCompare(b.name)),
      blocks: (rows.blocks || []).map((k) => ({ id: k.id, type: k.room_type, rooms: k.rooms, start: k.start_date, end: k.end_date, reason: k.reason || '' })) });
    // services (event hall, gym, pool ...) and the bookings made for them
    const svcAll = rows.services || [], svcById = Object.fromEntries(svcAll.map((x) => [x.id, x]));
    FD.servicesAll = svcAll.map((x) => ({ id: x.id, name: x.name, price: Number(x.price) || 0, unit: x.unit, exclusive: !!x.exclusive, active: x.active !== false, notes: x.notes || '', sort: x.sort || 0 }));
    FD.services = svcAll.filter((x) => x.active !== false).map((x) => ({ id: x.id, name: x.name, price: Number(x.price) || 0, unit: x.unit, exclusive: !!x.exclusive }));
    const svcPaid = {};
    (rows.svcPays || []).forEach((p) => { (svcPaid[p.booking_id] = svcPaid[p.booking_id] || []).push({ id: p.id, amount: Number(p.amount), method: p.method || '', note: p.note || '', at: p.created_at, by: p.recorded_by || '', day: dayOf(new Date(p.created_at)) }); });
    FD.svcBookings = (rows.svcBookings || []).filter((b) => b.status === 'booked').map((b) => { const sv = svcById[b.service_id] || {}; return { payments: svcPaid[b.id] || [], id: b.id, ref: b.id.slice(0, 8).toUpperCase(), serviceId: b.service_id, service: sv.name || 'Service', unit: sv.unit || '', exclusive: !!sv.exclusive,
      name: b.customer_name, phone: b.phone || '', start: b.starts_on, end: b.ends_on, startTime: String(b.start_time || '').slice(0, 5), endTime: String(b.end_time || '').slice(0, 5),
      qty: b.quantity, amount: Number(b.amount) || 0, paid: Number(b.paid) || 0, src: b.source || '', notes: b.notes || '', created: b.created_at }; });
    // cancelled bookings, newest first: a manager can still delete one, with any money kept from it (sql/046)
    const sumOf = (list) => Math.round((list || []).reduce((s, p) => s + p.amount, 0) * 100) / 100;
    const gone = (b, o) => Object.assign({ id: b.id, ref: b.id.slice(0, 8).toUpperCase(), at: b.cancelled_at || b.created_at, by: nameOf(b.cancelled_by), reason: b.cancel_reason || '' }, o);
    FD.cancelled = rows.bookings.filter((b) => b.status === 'cancelled').map((b) => gone(b, { kind: 'stay', guest: (guests[b.guest_id] || {}).name || 'Guest', what: b.room_type || 'Room', from: b.check_in, to: b.check_out, paid: sumOf(paidBy[b.id]) }))
      .concat((rows.svcBookings || []).filter((b) => b.status === 'cancelled').map((b) => gone(b, { kind: 'service', guest: b.customer_name, what: (svcById[b.service_id] || {}).name || 'Service', from: b.starts_on, to: b.ends_on, paid: sumOf(svcPaid[b.id]) })))
      .sort((a, b) => String(b.at).localeCompare(String(a.at)));
    window.FD_KB = kb;
    window.FD_FACTS = settings;
  };

  /* ---------- managing bookings: every change is a database function that checks availability and that the caller is staff ---------- */
  const REASONS = {
    name: () => "Enter the guest's name.",
    dates: () => 'Check the dates: check-out must be after check-in, check-in can be at most 7 days ago, and a stay can be at most 90 nights (a block, 365).',
    room_type: () => 'Choose a room type.',
    sold_out: (r) => 'No ' + (r.room_type || '') + ' rooms are free for those dates.',
    room_taken: () => 'That room number is already used by another stay on those dates.',
    same_type: (r) => 'This stay is already in ' + (r.room_type || 'that room type') + '.',
    amount: () => 'Enter a valid amount.',
    not_today: () => 'A guest can only be checked in now when they arrive today or earlier.',
    too_many: () => 'Choose between 1 and 60 rooms at a time.',
    not_left: () => 'A guest can be recorded as already gone only when their check-out day is today or earlier.',
    already: () => 'This booking is already cancelled.',
    in_house: () => 'This guest is checked in. Check them out instead of cancelling.',
    done: () => 'This stay is already finished.',
    not_found: () => 'That record no longer exists. Refresh the page.',
    not_booked: () => 'This booking is not waiting to check in.',
    desk_gone: () => 'Someone else has already dealt with this guest.',
    not_in_house: () => 'This guest is not checked in.',
    closed: () => 'This booking is closed, so its room cannot change.',
    early_no_room: (r) => 'No ' + (r.room_type || '') + ' room is free tonight, so this guest cannot check in before ' + new Date(r.check_in + 'T00:00:00Z').toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short', timeZone: 'UTC' }) + '. Offer another room type (cancel and rebook) or check them in on their day.',
    discount: () => 'A discount is a percentage from 0 to 100.',
    price: (r) => 'The agreed price for ' + (r.room_type || 'that room') + ' must be from 0 up to its normal price' + (r.list ? ', ' + window.FD.naira(r.list) + ' a night.' : '.'),
    room_number_of: () => 'Choose between 1 and 30 rooms.',
    undo_not_yours: () => 'Ask a manager or the owner: you can only undo a payment you recorded yourself, on the same day.',
    undo_refund_first: () => 'Undo the refund first, then this payment.',
    discount_limit: (r) => 'Front desk can give up to ' + r.max + '% off. Ask a manager for more.',
    phone_taken: () => 'Another guest already has that phone number. Open that guest instead.',
    room_name: () => 'Give the room type a name (up to 60 letters).',
    room_count: () => 'Enter how many rooms of this type the hotel has (0 or more).',
    room_price: () => 'Enter the price a night in naira (0 or more).',
    room_name_taken: (r) => 'There is already a room type called ' + (r.room_type || 'that') + '.',
    below_booked: (r) => r.used + ' ' + (r.room_type || '') + ' rooms are already booked or blocked on ' + new Date(r.night + 'T00:00:00Z').toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short', timeZone: 'UTC' }) + ', so the hotel needs at least ' + r.used + ' until then.',
    in_use: (r) => (r.room_type || 'This room type') + ' has bookings or blocked rooms, so it cannot be removed. Switch it off instead: it stops being sold and nothing is lost.',
    rooms: () => 'The number of rooms must be between 1 and the number the hotel has of that type.',
    service: () => 'That service is not available.',
    times: () => 'The end time must be after the start time.',
    quantity: () => 'Enter how many (at least 1).',
    taken: (r) => `${r.service} is already booked ${r.from === r.to ? 'on ' + dayWord(r.from) : 'from ' + dayWord(r.from) + ' to ' + dayWord(r.to)}. Choose another day.`,
    conflict: (r) => 'Only ' + r.free + ' ' + (r.room_type || '') + ' room' + (r.free === 1 ? ' is' : 's are') + ' free for those dates. Existing bookings already use the rest.',
  };
  const dayWord = (d) => (window.FD && window.FD.fmtDay ? window.FD.fmtDay(d) : d);
  const call = async (fn, args) => {
    let r;
    try { r = await rest('rpc/' + fn, { method: 'POST', body: JSON.stringify(args) }); }
    catch (e) { throw new Error(/not allowed/i.test(e.message) ? 'Your account is not allowed to do this.' : e.message); }
    if (r && r.ok === false) { const e = new Error((REASONS[r.reason] || (() => 'That could not be done.'))(r)); e.reason = r.reason; throw e; }
    return r;
  };
  const manage = {
    desk: {                                                        // guests who filled in the desk form and are waiting to pay (sql/063)
      list: () => call('staff_desk_list', { p_hotel: HOTEL.id }),
      switch: (on) => call('staff_desk_switch', { p_hotel: HOTEL.id, p_on: !!on }),
      checkIn: (a) => call('staff_desk_check_in', { p_id: a.id, p_rooms: a.rooms, p_nights: a.nights, p_paid: a.paid || 0, p_method: a.method || null, p_room_number: a.room || null, p_check_in_now: !!a.checkInNow, p_check_in: a.checkIn || null, p_discount_reason: a.discountReason || null }),
      remove: (id) => call('staff_desk_remove', { p_id: id }),
    },
    availability: (ci, co) => rest('rpc/staff_availability', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id, p_check_in: ci, p_check_out: co }) }),
    create: (a) => call('staff_create_booking', { p_hotel: HOTEL.id, p_name: a.name, p_phone: a.phone || null, p_room_type: a.type, p_check_in: a.ci, p_check_out: a.co, p_source: a.source,
      p_room_number: a.room || null, p_check_in_now: !!a.checkInNow, p_paid: a.paid || 0, p_payment_method: a.method || null,
      p_guest_id: a.guestId || null, p_discount: a.discount || 0, p_discount_reason: a.discountReason || null, p_price: a.price == null ? null : a.price, p_left: !!a.left }),
    createGroup: (a) => call('staff_create_group', { p_hotel: HOTEL.id, p_name: a.name, p_phone: a.phone || null, p_check_in: a.ci, p_check_out: a.co, p_rooms: a.rooms, p_source: a.source,
      p_check_in_now: !!a.checkInNow, p_paid: a.paid || 0, p_payment_method: a.method || null, p_guest_id: a.guestId || null, p_discount_reason: a.discountReason || null, p_left: !!a.left }),
    discount: (id, percent, reason, price) => call('staff_set_discount', { p_id: id, p_percent: percent, p_reason: reason || null, p_price: price == null ? null : price }),
    cancel: (id, reason, refund, all) => call('staff_cancel_booking', { p_id: id, p_reason: reason || null, p_refund: !!refund, p_all: !!all }),
    remove: (id, all, reason) => call('staff_delete_booking', { p_id: id, p_all: !!all, p_reason: reason || null }),
    status: (id, action) => call('staff_set_status', { p_id: id, p_action: action }),
    statusMany: async (ids, action) => {
      const r = await call('staff_set_status_many', { p_ids: ids, p_action: action });
      r.failed = (r.failed || []).map((f) => Object.assign({}, f, { text: (REASONS[f.reason] || (() => 'it could not be done'))(f).replace(/\.$/, '') }));
      return r;
    },
    room: (id, room) => call('staff_set_room', { p_id: id, p_room: room }),
    // move one room of a stay to another room type: an upgrade, or a move down (sql/066). keepPrice = a free upgrade at the price they pay now.
    roomType: (id, type, keepPrice) => call('staff_set_room_type', { p_id: id, p_room_type: type, p_keep_price: !!keepPrice, p_room: null }),
    checkout: async (id, day, all) => {
      try { return await call(all ? 'staff_set_checkout_all' : 'staff_set_checkout', { p_id: id, p_check_out: day }); }
      catch (e) {
        if (e.reason === 'dates') e.message = all ? 'That check-out day does not work for every room: it must be after each room\'s check-in day, not before today for a guest who is here, and within 90 nights.' : 'Choose a check-out day after the check-in day (not before today for a guest who is here), within 90 nights.';
        else if (e.reason === 'done') e.message = 'This stay is finished, so its dates cannot change.';
        throw e;
      }
    },
    // change the check-in day, the check-out day or both of one room (all = every room of its booking). A day left null stays as it is (sql/065).
    dates: async (id, checkIn, checkOut, all) => {
      try { return await call(all ? 'staff_set_dates_all' : 'staff_set_dates', { p_id: id, p_check_in: checkIn || null, p_check_out: checkOut || null }); }
      catch (e) {
        if (e.reason === 'dates') e.message = all ? 'Those days do not work for every room: check-out must be after check-in, a guest who is here cannot arrive after today, a booked guest cannot arrive more than 7 days ago, and a stay can be at most 90 nights.'
          : 'Those days do not work: check-out must be after check-in, a guest who is here cannot arrive after today (or leave before it), a booked guest cannot arrive more than 7 days ago, and a stay can be at most 90 nights.';
        else if (e.reason === 'done') e.message = 'This stay is finished, so its dates cannot change.';
        throw e;
      }
    },
    pay: (id, amount, method, note) => call('staff_record_payment', { p_id: id, p_amount: amount, p_method: method || null, p_note: note || null }),
    payGroup: (id, amount, method, note) => call('staff_record_group_payment', { p_id: id, p_amount: amount, p_method: method || null, p_note: note || null }),
    undoPay: (paymentId) => call('staff_undo_payment', { p_payment_id: paymentId }),
    undoServicePay: (paymentId) => call('staff_undo_service_payment', { p_payment_id: paymentId }),
    block: (a) => call('staff_add_block', { p_hotel: HOTEL.id, p_room_type: a.type, p_rooms: a.rooms, p_start: a.start, p_end: a.end, p_reason: a.reason || null }),
    unblock: (id) => call('staff_remove_block', { p_id: id }),
    serviceCreate: async (a) => {
      try {
        return await call('staff_create_service_booking', { p_hotel: HOTEL.id, p_service: a.service, p_name: a.name, p_phone: a.phone || null, p_start: a.start, p_end: a.end || a.start,
          p_start_time: a.startTime || null, p_end_time: a.endTime || null, p_quantity: a.qty || 1, p_amount: a.amount == null || a.amount === '' ? null : a.amount, p_paid: a.paid || 0,
          p_source: a.source || 'walk-in', p_notes: a.notes || null, p_payment_method: a.method || null });
      } catch (e) {
        if (e.reason === 'dates') e.message = 'Choose a date from today onward. The last day cannot be before the first, and a booking can last at most a year.';
        throw e;
      }
    },
    serviceCancel: (id, reason, refund) => call('staff_cancel_service_booking', { p_id: id, p_reason: reason || null, p_refund: !!refund }),
    serviceRemove: (id, reason) => call('staff_delete_service_booking', { p_id: id, p_reason: reason || null }),
    servicePay: (id, amount, method, note) => call('staff_service_payment', { p_id: id, p_amount: amount, p_method: method || null, p_note: note || null }),
  };

  /* ---------- a Show / Hide button inside a password box, so people can check what they typed (call once the box is in its form) ---------- */
  const revealable = (input) => {
    const wrap = document.createElement('div'), b = document.createElement('button');
    wrap.className = 'pwrap'; b.type = 'button'; b.className = 'pwshow'; b.setAttribute('aria-controls', input.id);
    const set = (show) => { input.type = show ? 'text' : 'password'; b.textContent = show ? 'Hide' : 'Show'; b.setAttribute('aria-label', (show ? 'Hide' : 'Show') + ' password'); };
    input.setAttribute('spellcheck', 'false'); input.setAttribute('autocapitalize', 'none'); input.setAttribute('autocorrect', 'off');   // while shown it is an ordinary box
    b.addEventListener('mousedown', (e) => e.preventDefault());                       // the typing cursor (and a phone's keyboard) stays put
    b.addEventListener('click', () => set(input.type === 'password'));
    if (input.form) input.form.addEventListener('submit', () => set(false));          // hidden again once sent
    input.before(wrap); wrap.append(input, b); set(false);
  };

  /* ---------- passwords: a one-time password must be replaced at first sign-in; anyone can change theirs later ---------- */
  const claims = async () => { try { return JSON.parse(atob((await token()).split('.')[1].replace(/-/g, '+').replace(/_/g, '/'))); } catch (e) { return {}; } };
  const putPassword = async (password) => {
    const a = store.get(); if (!a) throw new Error('signed-out');
    const r = await fetch(SB + '/auth/v1/user', { method: 'PUT', headers: { apikey: ANON, authorization: 'Bearer ' + (await token()), 'content-type': 'application/json' }, body: JSON.stringify({ password, data: { must_change_password: false } }) });
    const j = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(j.msg || j.error_description || j.message || 'Could not change the password.');
    store.set(await authCall('refresh_token', { refresh_token: a.refresh }));        // a fresh token without the "must change" flag
  };
  const passwordDialog = (forced) => new Promise((resolve) => {
    const mk = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text) e.textContent = text; return e; };
    const dlg = mk('dialog', 'mdlg'), head = mk('div', 'mhead'), h2 = mk('h2', '', forced ? 'Choose your own password' : 'Change your password');
    dlg.setAttribute('aria-labelledby', 'pwt'); h2.id = 'pwt'; head.append(h2);
    const done = (ok) => { try { dlg.close(); } catch (e) { /* not open */ } dlg.remove(); resolve(ok); };
    if (!forced) { const c = mk('button', 'btn line small', 'Close'); c.type = 'button'; c.addEventListener('click', () => done(false)); head.append(c); }
    const form = mk('form', 'msec'); form.style.padding = '16px 20px 20px';
    const field = (label, id) => { const box = mk('div', 'mfield'), l = mk('label', '', label), i = mk('input', 'minput'); i.type = 'password'; i.id = id; l.htmlFor = id; i.setAttribute('autocomplete', 'new-password'); i.required = true; box.append(l, i); return [box, i]; };
    const [l1, p1] = field('New password', 'pw1'), [l2, p2] = field('Type it again', 'pw2');
    const err = mk('p', 'merr'); err.setAttribute('role', 'alert');
    const go = mk('button', 'btn', 'Save password'); go.type = 'submit';
    form.append(mk('p', 'mhint', forced ? 'You signed in with a one-time password. Choose a password only you know (at least 10 characters) to carry on.' : 'Choose a new password (at least 10 characters).'), l1, l2, err, go);
    revealable(p1); revealable(p2);
    form.addEventListener('submit', async (e) => {
      e.preventDefault(); err.textContent = '';
      if (p1.value.length < 10) { err.textContent = 'Use at least 10 characters.'; return; }
      if (p1.value !== p2.value) { err.textContent = 'The two passwords are not the same.'; return; }
      go.disabled = true;
      try { await putPassword(p1.value); done(true); } catch (x) { err.textContent = x.message; go.disabled = false; }
    });
    dlg.append(head, form);
    if (forced) dlg.addEventListener('cancel', (e) => e.preventDefault());           // Escape must not skip it
    document.body.append(dlg); dlg.showModal(); p1.focus();
  });

  /* ---------- the public object app.js uses ---------- */
  const RANK = { staff: 1, manager: 2, owner: 3, admin: 4 };
  const NEEDS = { enquiries: 'manager', ratings: 'manager', facts: 'manager', settings: 'manager', team: 'manager', earnings: 'owner', hotels: 'admin', activity: 'manager' };   // each restricted page and the lowest role that may open it
  // Earnings: the owner, or a manager once the owner has switched it on for managers (the database checks the same rule: can_see_earnings)
  const seesEarnings = async () => Alejo.can('owner') || (Alejo.can('manager') && (await rest('rpc/can_see_earnings', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id }) }).catch(() => false)) === true);
  const Alejo = {
    live: false, me: null, denied: false, revealable,
    can: (min) => !!Alejo.me && (RANK[Alejo.me.role] || 0) >= (RANK[min] || 99),
    signedIn: () => !!store.get(),
    async signIn(email, password, keep) {
      const a = await authCall('password', { email, password });
      store.clear(); store.set(a);
      try { if (keep) sessionStorage.setItem(WANT, '1'); } catch (e) { /* private mode */ }
    },
    async signOut() {
      // this device stops getting this person's notifications; never let that hold up signing out
      try { if (window.AlejoPush) await Promise.race([window.AlejoPush.forget(), new Promise((r) => setTimeout(r, 3000))]); } catch (e) { /* offline */ }
      store.clear(); location.href = '/app/index.html';
    },
    push: {                                                          // push notifications for this device (sql/062, push.js)
      save: (sub, kinds, device) => rest('rpc/push_save', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id, p_endpoint: sub.endpoint, p_p256dh: sub.keys.p256dh, p_auth: sub.keys.auth, p_kinds: kinds, p_device: device }) }),
      get: (endpoint) => rest('rpc/push_get', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id, p_endpoint: endpoint }) }),
      test: (endpoint) => rest('rpc/push_test', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id, p_endpoint: endpoint }) }),
      off: (endpoint) => rest('rpc/push_forget', { method: 'POST', body: JSON.stringify({ p_endpoint: endpoint, p_hotel: HOTEL.id }) }),
      forget: (endpoint) => rest('rpc/push_forget', { method: 'POST', body: JSON.stringify({ p_endpoint: endpoint }) }),
    },
    async reply(escId, answer, learn) {
      const t = await token();
      const r = await fetch(SB + '/functions/v1/staff-reply', { method: 'POST', headers: { apikey: ANON, authorization: 'Bearer ' + t, 'content-type': 'application/json' }, body: JSON.stringify({ escalation_id: escId, answer, learn: !!learn }) });
      const j = await r.json().catch(() => ({}));
      if (!r.ok) throw new Error(j.error || 'Could not send the reply.');
    },
    async waReply(waId, text) {                                       // a reply to a guest on WhatsApp (whatsapp-reply checks the sender is this hotel's staff and that WhatsApp's 24 hour window is open)
      const t = await token();
      const r = await fetch(SB + '/functions/v1/whatsapp-reply', { method: 'POST', headers: { apikey: ANON, authorization: 'Bearer ' + t, 'content-type': 'application/json' }, body: JSON.stringify({ hotel_id: HOTEL.id, wa_id: waId, text }) });
      const j = await r.json().catch(() => ({}));
      if (!r.ok) throw new Error(j.error || 'Could not send the reply.');
    },
    resolve: (ids) => rest(hq('escalations?id=in.(' + ids.join(',') + ')&status=eq.open'), { method: 'PATCH', headers: { prefer: 'return=minimal' }, body: JSON.stringify({ status: 'answered', staff_answer: '', answered_at: new Date().toISOString() }) }),
    saveFact: (key, value) => rest('hotel_settings?on_conflict=hotel_id,key', { method: 'POST', headers: { prefer: 'resolution=merge-duplicates,return=minimal' }, body: JSON.stringify({ hotel_id: HOTEL.id, key, value, updated_at: new Date().toISOString() }) }),
    deleteAnswer: (id) => rest(hq('knowledge_entries?id=eq.' + encodeURIComponent(id)), { method: 'DELETE', headers: { prefer: 'return=minimal' } }),
    addAnswer: (q, a) => rest('knowledge_entries', { method: 'POST', headers: { prefer: 'return=minimal' }, body: JSON.stringify({ hotel_id: HOTEL.id, id: 'staff-' + (crypto.randomUUID ? crypto.randomUUID() : String(Date.now())), category: 'staff', question: q, answer: a, source: 'staff' }) }),
    take: (ids, name) => rest(hq('escalations?id=in.(' + ids.join(',') + ')&status=eq.open'), { method: 'PATCH', headers: { prefer: 'return=minimal' }, body: JSON.stringify({ assigned_to: name, assigned_at: name ? new Date().toISOString() : null }) }),   // name = null releases it
    clock: () => shown(new Date()),
    manage,
    guests: {                                                      // the Guests page and the guest search in New booking (sql/037)
      find: (q) => rest('rpc/staff_find_guests', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id, p_q: q || '', p_limit: 20 }) }),
      profile: (id) => call('staff_guest_profile', { p_hotel: HOTEL.id, p_guest: id }),
      save: (a) => call('staff_save_guest', { p_hotel: HOTEL.id, p_guest: a.id, p_name: a.name, p_phone: a.phone || null, p_notes: a.notes || null, p_usual_discount: a.usualDiscount || 0 }),
    },
    activity: {                                                    // the Activity page, managers and the owner (sql/038)
      feed: (a) => rest('rpc/activity_feed', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id, p_from: a.from, p_to: a.to, p_actor: a.actor || null, p_action: a.action || null, p_limit: a.limit || 300 }) }),
      summary: (a) => rest('rpc/activity_summary', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id, p_from: a.from, p_to: a.to }) }),
    },
    rooms: {                                                       // Settings > Rooms (sql/032): the database checks the person is a manager or the owner
      save: (a) => call('manager_save_room_type', { p_hotel: HOTEL.id, p_old_name: a.oldName || null, p_name: a.name, p_total: a.total, p_rate: a.rate,
        p_description: a.description || null, p_active: a.active !== false }),
      remove: (name) => call('manager_remove_room_type', { p_hotel: HOTEL.id, p_name: name }),
    },
    photos: {                                                      // Settings > Photos (sql/041): only a manager or the owner can add or remove
      list: () => rest(hq('hotel_photos?select=id,subject,path&order=subject,created_at')),
      url: (path) => SB + '/storage/v1/object/public/hotel-photos/' + path,
      add: async (subject, blob) => {
        const path = HOTEL.id + '/' + (crypto.randomUUID ? crypto.randomUUID() : Date.now() + '-' + Math.random().toString(36).slice(2)) + '.jpg';
        const file = async (method, body) => fetch(SB + '/storage/v1/object/hotel-photos/' + path, { method, body, headers: { apikey: ANON, authorization: 'Bearer ' + await token(), ...(body ? { 'content-type': 'image/jpeg' } : {}) } });
        const up = await file('POST', blob);
        if (!up.ok) throw new Error(up.status === 400 || up.status === 403 ? 'The picture was not accepted. Only a manager can add pictures.' : 'Could not send the picture. Try again.');
        try { await rest('hotel_photos', { method: 'POST', headers: { prefer: 'return=minimal' }, body: JSON.stringify({ hotel_id: HOTEL.id, subject, path }) }); }
        catch (e) { await file('DELETE').catch(() => {}); throw e; }        // never leave a file that nothing lists
      },
      remove: async (photo) => {
        const r = await rest(hq('hotel_photos?id=eq.' + encodeURIComponent(photo.id)), { method: 'DELETE', headers: { prefer: 'return=representation' } });
        if (!r || !r.length) throw new Error('Only a manager can remove pictures.');
        await fetch(SB + '/storage/v1/object/hotel-photos/' + photo.path, { method: 'DELETE', headers: { apikey: ANON, authorization: 'Bearer ' + await token() } }).catch(() => {});
      },
    },
    services: {                                                    // the Settings screen: only a manager's changes get through (row-level security says so)
      save: async (a) => {
        const body = { name: a.name, price: a.price, unit: a.unit, exclusive: !!a.exclusive, active: a.active !== false, notes: a.notes || null, sort: a.sort || 0 };
        let r;
        try {
          r = a.id ? await rest(hq('hotel_services?id=eq.' + encodeURIComponent(a.id)), { method: 'PATCH', headers: { prefer: 'return=representation' }, body: JSON.stringify(body) })
                   : await rest('hotel_services', { method: 'POST', headers: { prefer: 'return=representation' }, body: JSON.stringify(Object.assign({ hotel_id: HOTEL.id }, body)) });
        } catch (e) { throw new Error(/duplicate key|unique/i.test(e.message) ? 'You already have a service with that name.' : /row-level security|permission/i.test(e.message) ? 'Only a manager can change services.' : e.message); }
        if (!r || !r.length) throw new Error('Only a manager can change services.');
      },
      remove: async (id) => {
        let r;
        try { r = await rest(hq('hotel_services?id=eq.' + encodeURIComponent(id)), { method: 'DELETE', headers: { prefer: 'return=representation' } }); }
        catch (e) { throw new Error(/foreign key|violates/i.test(e.message) ? 'This service has bookings, so it cannot be deleted. Switch it off instead.' : e.message); }
        if (!r || !r.length) throw new Error('Only a manager can delete services.');
      },
    },
    team: async (action, a) => {                                    // the Team screen (edge function staff-team; it checks what the caller's role may do at this hotel)
      const t = await token();
      const r = await fetch(SB + '/functions/v1/staff-team', { method: 'POST', headers: { apikey: ANON, authorization: 'Bearer ' + t, 'content-type': 'application/json' }, body: JSON.stringify(Object.assign({ action, hotel_id: HOTEL.id }, a || {})) });
      const j = await r.json().catch(() => ({}));
      if (!r.ok) throw new Error(j.error || 'That could not be done.');
      return j;
    },
    changePassword: () => passwordDialog(false),
    ratings: (days) => rest('rpc/ratings_report', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id, p_days: days }) }),
    report: (days) => rest('rpc/enquiry_report', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id, p_days: days }) }),
    // the dates and rooms visitors tried on the website's booking form, newest first (sql/054): managers and up
    webSearches: (days) => rest(hq('web_searches?select=visitor,at,check_in,check_out,rooms,is_full&order=at.desc&limit=1000&at=gte.' + new Date(Date.now() - days * 86400000).toISOString())),
    // what visitors asked the chat on the hotel's website, newest first (sql/053): managers and up
    webChats: (days) => rest(hq('web_chats?select=convo,at,question,reply,outcome&order=at.desc&limit=500&at=gte.' + new Date(Date.now() - days * 86400000).toISOString())),
    earnings: (from, to) => rest('rpc/earnings_report', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id, p_from: from, p_to: to }) }),   // owner only (sql/029): the database refuses anyone else
    earningsForManagers: async () => { const r = await rest('hotels?select=earnings_for_managers&id=eq.' + HOTEL.id).catch(() => null); return !!(r && r[0] && r[0].earnings_for_managers); },
    setEarningsForManagers: (on) => rest('rpc/owner_set_earnings_access', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id, p_on: !!on }) }),
    hotel: () => HOTEL, hotels: () => HOTELS, retryable, keepTrying,
    // Alejo's own admins (sql/030): every hotel with its on/off switch; the database refuses anyone else
    adminHotels: () => rest('rpc/admin_hotels', { method: 'POST', body: '{}' }),
    setHotelActive: (id, on) => rest('rpc/admin_set_hotel_active', { method: 'POST', body: JSON.stringify({ p_hotel: id, p_on: !!on }) }),
    openHotel: (id) => { try { localStorage.setItem(HKEY, id); } catch (e) { /* private mode */ } location.href = '/app/index.html'; },
    async ask(question) {                                           // the staff copilot: answers from the hotel's live records (edge function staff-copilot)
      const t = await token();
      const r = await fetch(SB + '/functions/v1/staff-copilot', { method: 'POST', headers: { apikey: ANON, authorization: 'Bearer ' + t, 'content-type': 'application/json' }, body: JSON.stringify({ question, hotel_id: HOTEL.id }) });
      const j = await r.json().catch(() => ({}));
      if (!r.ok) throw new Error(j.error || 'The assistant could not answer just now.');
      return j.answer;
    },
    async typing(escId) {                                           // shows "typing..." to the guest in Telegram while staff write (about 5 s each time)
      const t = await token();
      await fetch(SB + '/functions/v1/staff-typing', { method: 'POST', headers: { apikey: ANON, authorization: 'Bearer ' + t, 'content-type': 'application/json' }, body: JSON.stringify({ escalation_id: escId }) });
    },
  };
  window.Alejo = Alejo;

  /* ---------- keeping the screens current ---------- */
  const emit = (name, detail) => window.dispatchEvent(new CustomEvent(name, { detail }));
  let liveState = 'on', lastUpdate = null, refreshing = false, again = false, timer = null, connected = false, beat = 0;
  const paintLive = () => {                                         // "Live, updated 17:52" with a dot that pulses on every update
    const n = document.getElementById('demoNote');
    if (!n || !Alejo.live) return;
    const dot = document.createElement('span'), txt = document.createElement('span');
    dot.className = 'live-dot' + (liveState === 'on' ? ' pulse' : ' off');
    txt.textContent = liveState === 'on' ? 'Live, updated ' + (lastUpdate ? shown(lastUpdate) : '') : 'Reconnecting…';
    n.replaceChildren(dot, txt);
  };
  const doRefresh = async () => {
    if (refreshing) { again = true; return; }
    refreshing = true;
    try { build(await fetchRows()); lastUpdate = new Date(); liveState = 'on'; paintLive(); emit('alejo:data', {}); }
    catch (e) { if (e.message === 'signed-out') { location.replace('/app/login.html?expired=1'); return; } liveState = 'off'; paintLive(); }
    refreshing = false;
    if (again) { again = false; doRefresh(); }
  };
  Alejo.refresh = doRefresh;
  const scheduleRefresh = () => { clearTimeout(timer); timer = setTimeout(doRefresh, 400); };     // several changes at once become one refresh

  const TABLES = ['messages', 'whatsapp_messages', 'escalations', 'bookings', 'guests', 'knowledge_entries', 'hotel_settings', 'booking_payments', 'room_blocks'];
  const onChange = (table, p) => {
    if (table === 'escalations' && p.eventType === 'INSERT') emit('alejo:new', { text: 'A guest needs you: ' + String((p.new || {}).question || '').slice(0, 80) });
    if (table === 'bookings' && p.eventType === 'INSERT') emit('alejo:new', { text: 'New booking received.' });
    scheduleRefresh();
  };
  const loadLib = () => new Promise((resolve, reject) => {
    if (window.supabase) return resolve();
    const el = document.createElement('script');
    el.src = 'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.45.4/dist/umd/supabase.js';   // pinned; only signed-in staff ever load it
    el.onload = resolve; el.onerror = reject; document.head.append(el);
  });
  const startRealtime = async () => {
    try {
      await loadLib();
      const client = window.supabase.createClient(SB, ANON, { auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false } });
      client.realtime.setAuth(await token());
      const ch = client.channel('alejo-live');
      TABLES.forEach((table) => ch.on('postgres_changes', { event: '*', schema: 'public', table, filter: 'hotel_id=eq.' + HOTEL.id }, (p) => onChange(table, p)));
      ch.subscribe((status) => {
        connected = status === 'SUBSCRIBED';
        liveState = connected ? 'on' : 'off'; paintLive();
        if (connected) scheduleRefresh();                           // catch anything that happened while we were not listening
      });
      try {                                                        // services: until sql/025 is applied this channel simply gets nothing, and the 15 s refresh covers it
        const sc = client.channel('alejo-live-services');
        ['hotel_services', 'service_bookings', 'service_payments'].forEach((table) => sc.on('postgres_changes', { event: '*', schema: 'public', table, filter: 'hotel_id=eq.' + HOTEL.id }, () => scheduleRefresh()));
        sc.subscribe(() => { /* status is not shown: the main channel owns the live light */ });
      } catch (e) { /* ignore */ }
      setInterval(async () => { try { client.realtime.setAuth(await token()); } catch (e) { /* signed out elsewhere */ } }, 4 * 60000);
    } catch (e) { liveState = 'off'; paintLive(); }
  };
  // the safety net: when realtime is down, refresh every 15 s; when it is up, still once a minute; and whenever the tab comes back into view
  setInterval(() => { if (Alejo.live && !document.hidden && (!connected || ++beat % 4 === 0)) doRefresh(); }, 15000);
  document.addEventListener('visibilitychange', () => { if (Alejo.live && !document.hidden) doRefresh(); });

  /* ---------- header: who is looking, and how to sign in or out ---------- */
  let dressed = false;
  const dress = () => {
    if (dressed) return;
    dressed = true;
    const note = document.getElementById('demoNote'), slot = document.getElementById('authSlot');
    if (!slot) return;
    if (Alejo.live) {
      if (note) paintLive();
      if (Alejo.me) {
        const who = Alejo.me.name || Alejo.me.email || '?';
        const acct = document.getElementById('acct'), nm = document.getElementById('meName'), role = document.getElementById('meRole');
        if (acct) { acct.textContent = who.split(/[ @]/).filter(Boolean).map((p) => p[0].toUpperCase()).slice(0, 2).join(''); acct.title = who + ', ' + Alejo.me.role; }
        if (nm) nm.textContent = who;
        if (role) role.textContent = Alejo.me.role === 'admin' ? 'Alejo admin' : Alejo.me.role.charAt(0).toUpperCase() + Alejo.me.role.slice(1);
      }
      document.querySelectorAll('.nav a').forEach((a) => {          // links to pages this role cannot open leave the menu
        const m = (a.getAttribute('href') || '').match(/\/(enquiries|ratings|knowledge|settings|team|earnings|hotels|activity)\.html/);
        if (m && (m[1] === 'earnings' ? !Alejo.seeEarnings : m[1] === 'hotels' ? !Alejo.can('admin') : !Alejo.can('manager'))) a.remove();
      });
      const nav = document.querySelector('.nav');
      if (nav && Alejo.can('admin') && !nav.querySelector('a[href="/app/hotels.html"]')) {   // Alejo's admins get every hotel's switch, under its own heading
        const hd = document.createElement('p'), a = document.createElement('a');
        hd.className = 'nav-h'; hd.textContent = 'Alejo admin'; a.href = '/app/hotels.html'; a.textContent = 'Hotels';
        nav.append(hd, a);
      }
      if (!Alejo.can('admin')) document.querySelectorAll('.nav .nav-h.admin-h').forEach((x) => x.remove());
      if (!Alejo.can('manager')) { const hd = document.querySelector('.nav .nav-h'); if (hd) hd.remove(); }
      if (Alejo.denied) {                                           // landing on one anyway explains why, instead of an empty or failing page
        const main = document.getElementById('main');
        if (main) {
          const box = document.createElement('div'), t = document.createElement('h1'), p = document.createElement('p');
          box.className = 'title-row'; p.className = 'sub';
          t.textContent = Alejo.deniedFor === 'admin' ? 'This page is for Alejo admins' : Alejo.deniedFor === 'owner' ? 'This page is for the hotel owner' : 'This page is for managers';
          p.textContent = Alejo.deniedFor === 'admin' ? 'It lists every hotel on Alejo, so only the Alejo team can open it.'
            : 'Your account cannot open this page. Ask ' + (Alejo.deniedFor === 'owner' ? 'the owner' : 'a manager or the owner') + ' if you need something changed here.';
          const d = document.createElement('div'); d.append(t, p); box.append(d); main.replaceChildren(box);
        }
      }
      const scope = document.querySelector('.scope');
      if (scope && HOTEL) {
        const nm2 = scope.querySelector('b'), where = scope.querySelector('span');
        if (nm2) nm2.textContent = HOTEL.name;
        if (where) where.textContent = (window.FD_FACTS && window.FD_FACTS.HOTEL_ADDRESS ? String(window.FD_FACTS.HOTEL_ADDRESS).slice(0, 38) : String(HOTEL.timezone || '').replace(/^.*\//, '').replace(/_/g, ' '));
        document.querySelectorAll('.sub').forEach((el) => { el.textContent = el.textContent.replace('BrightSide Hotel', HOTEL.name); });
      }
      if (HOTELS.length > 1) {                                       // someone who works at several hotels (or Alejo's admin) picks which one is on screen
        const pick = document.createElement('select'); pick.setAttribute('aria-label', 'Hotel'); pick.className = 'web-link';
        HOTELS.forEach((h) => { const o = document.createElement('option'); o.value = h.id; o.textContent = h.name; if (h.id === HOTEL.id) o.selected = true; pick.append(o); });
        pick.addEventListener('change', () => { try { localStorage.setItem(HKEY, pick.value); } catch (e) { /* private mode */ } location.reload(); });
        slot.append(pick);
      }
      const pw = document.createElement('button'); pw.type = 'button'; pw.className = 'web-link'; pw.textContent = 'Change password'; pw.addEventListener('click', () => { passwordDialog(false); });
      if (window.AlejoPush) {
        const nb = document.createElement('button'); nb.type = 'button'; nb.className = 'web-link'; nb.textContent = 'Notifications'; nb.addEventListener('click', () => window.AlejoPush.open());
        slot.append(nb);
      }
      slot.append(pw);
      const b = document.createElement('button'); b.type = 'button'; b.className = 'web-link'; b.textContent = 'Sign out'; b.addEventListener('click', Alejo.signOut);
      slot.append(b);
    } else {
      const a = document.createElement('a'); a.className = 'web-link'; a.href = '/app/login.html'; a.textContent = 'Sign in';
      slot.append(a);
    }
  };

  /* ---------- load ---------- */
  window.AlejoReady = (async () => {
    if (document.body && document.body.dataset.page === 'login') return false;
    const dressWhenReady = () => (document.readyState === 'loading' ? document.addEventListener('DOMContentLoaded', dress) : dress());
    if (!Alejo.signedIn()) { dressWhenReady(); return false; }
    let wait = 2000;
    for (;;) {
    try {
      if (((await claims()).user_metadata || {}).must_change_password === true) await passwordDialog(true);     // nothing loads until they choose their own password
      await chooseHotel();
      const [rows, me] = await Promise.all([fetchRows(), loadMe()]);
      Alejo.me = me;
      store.settle(me.role, HOTELS.length);
      Alejo.seeEarnings = await seesEarnings();
      const page = document.body && document.body.dataset.page, pageNeed = NEEDS[page];
      Alejo.denied = page === 'earnings' ? !Alejo.seeEarnings : !!pageNeed && !Alejo.can(pageNeed); Alejo.deniedFor = pageNeed;
      build(rows);
      Alejo.live = true; lastUpdate = new Date();
      try { if (!sessionStorage.getItem('alejo_signin_noted')) { sessionStorage.setItem('alejo_signin_noted', '1'); rest('rpc/note_signin', { method: 'POST', body: JSON.stringify({ p_hotel: HOTEL.id }) }).catch(() => {}); } } catch (e) { /* private mode */ }
      dressWhenReady();
      startRealtime();                                              // from here on the screens update by themselves
      return true;
    } catch (e) {
      if (e.message === 'signed-out') { location.replace('/app/login.html?expired=1'); return new Promise(() => {}); }
      if (retryable(e)) { await pause(wait); wait = Math.min(wait * 2, 30000); continue; }   // no network or a server hiccup: keep loading and try again
      store.clear();                                                // refused (for example, not on this hotel's staff list): say why on the sign-in page, never show the sample hotel
      location.replace('/app/login.html?why=' + encodeURIComponent(String(e.message || 'This account could not open the dashboard.').slice(0, 160)));
      return new Promise(() => {});
    }
    }
  })();
  window.AlejoReady.finally(() => { if (window.AlejoBoot) window.AlejoBoot.ready(); });   // registered before any page awaits it, so the pages have drawn by the time boot.js lifts the outlines
})();
