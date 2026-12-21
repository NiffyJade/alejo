/* Alejo dashboard: Bookings, the rules behind the stay panel. No screen code, so it is tested in Node (execution/test_stay.js).
   A stay is at one of six journey stages (0 booked, 1 reminder sent, 2 checked in, 3 checkout reminder sent, 4 checked out, 5 thanked).
   Only two stage changes are made by a person: check in and check out. The reminders and the thank-you are sent by the scheduler,
   so the panel never offers buttons for them. */
(function (root) {
  'use strict';
  const STEPS = ['Booked', 'Reminder sent', 'Checked in', 'Checkout reminder', 'Checked out', 'Thanked'];

  // what the one main button does for this stay (null: nothing for a person to do)
  const primary = (b, today) => {
    if (b.stage >= 4) return null;
    if (b.stage >= 2) return { act: 'checkout', label: 'Check out guest', early: false };
    return b.in > today ? { act: 'checkin', label: 'Check in early', early: true } : { act: 'checkin', label: 'Check in guest', early: false };
  };

  // money on the stay: nothing recorded yet and fully paid look different from part paid
  const pay = (b) => {
    const total = Number(b.total) || 0, paid = Number(b.paid) || 0;
    if (!(total > 0)) return { state: 'none', paid, total, balance: 0, pct: 0 };
    const balance = Math.max(0, total - paid);
    return { state: paid >= total ? 'paid' : paid > 0 ? 'part' : 'unpaid', paid, total, balance, pct: Math.min(100, Math.round((paid / total) * 100)) };
  };

  // dates and nights: 19 nights from a check-in date gives the check-out date
  const addDays = (day, n) => new Date(Date.parse(day + 'T00:00:00Z') + n * 86400000).toISOString().slice(0, 10);
  const nightsBetween = (from, to) => Math.round((Date.parse(to + 'T00:00:00Z') - Date.parse(from + 'T00:00:00Z')) / 86400000);

  // One room's price a night, from an agreed price (mode 'price') or a percentage off (mode 'percent'). The database does the same sums
  // (sql/045): an agreed price is kept exactly; a percentage is rounded to the whole naira. ok: false when the figure cannot be used.
  const discounted = (list, mode, value) => {
    const blank = value === '' || value == null, v = Number(value);
    list = Number(list) || 0;
    if (blank) return { ok: true, rate: list, percent: 0, price: null };
    if (mode === 'price') {
      const price = Math.round(v * 10000) / 10000;          // an agreed price a night is kept to 4 decimals (sql/067), so a total over 3 nights can be exact
      if (!(price >= 0) || !(list > 0) || price > list) return { ok: false, rate: list, percent: 0, price };
      return { ok: true, rate: price, percent: Math.round((1 - price / list) * 10000) / 100, price };
    }
    if (!(v >= 0 && v <= 100)) return { ok: false, rate: list, percent: 0, price: null };
    return { ok: true, rate: v > 0 ? Math.round(list * (1 - v / 100)) : list, percent: v, price: null };
  };
  // Several rooms on one booking: lines = [{ type, qty, mode, value, nights?, checkIn? }], types = [{ name, rate }], nights and checkIn = the booking's own.
  // A line may arrive on a different day and/or stay a different number of nights (blank: the booking's own). With only an arrival day it
  // stays as many nights as the booking; with only nights they count from the booking's check-in. The database does the same (sql/052).
  const MAX_NIGHTS = 90;
  const isDay = (d) => /^\d{4}-\d{2}-\d{2}$/.test(d || '') && new Date(d + 'T00:00:00Z').toISOString().slice(0, 10) === d;
  const lineStay = (l, nights, checkIn) => {
    const blankN = l.nights === '' || l.nights == null, blankD = l.checkIn === '' || l.checkIn == null;
    const n = blankN ? Math.floor(Number(nights) || 0) : Number(l.nights);
    const nightsOk = blankN || (Number.isInteger(n) && n >= 1 && n <= MAX_NIGHTS), checkInOk = blankD || isDay(l.checkIn);
    const ci = blankD ? checkIn || '' : l.checkIn, co = ci && isDay(ci) && nightsOk && n > 0 ? addDays(ci, n) : '';
    return { nights: n, own: !blankN || !blankD, nightsOk, checkInOk, ci, co };
  };
  const quote = (lines, types, nights, checkIn) => {
    const rows = lines.map((l) => {
      const list = ((types || []).find((t) => t.name === l.type) || {}).rate || 0, qty = Math.max(0, Math.floor(Number(l.qty) || 0)), d = discounted(list, l.mode, l.value);
      const n = lineStay(l, nights, checkIn);
      // bump: rooms of the line whose total is one kobo more (bumpRate is their price a night), so that an agreed total that does not split evenly
      // over the rooms still adds up exactly. Each room's total is its price a night times the nights, rounded to the kobo (sql/067).
      const bump = Math.min(qty, Math.max(0, Math.floor(Number(l.bump) || 0))), nn = Math.max(0, n.nightsOk ? n.nights : 0);
      const roomT = Math.round(d.rate * nn * 100) / 100, bumpT = bump ? Math.round((Number(l.bumpRate) || d.rate) * nn * 100) / 100 : roomT;
      return Object.assign({ type: l.type, qty, list, bump, bumpRate: bump ? Number(l.bumpRate) || d.rate : d.rate, total: Math.round((roomT * qty + bump * (bumpT - roomT)) * 100) / 100 }, d, n);
    });
    return { rows, rooms: rows.reduce((s, r) => s + r.qty, 0), total: Math.round(rows.reduce((s, r) => s + r.total, 0) * 100) / 100,
             ok: rows.every((r) => r.ok && r.nightsOk && r.checkInOk && r.qty >= 1), mixed: rows.some((r) => r.ci !== rows[0].ci || r.nights !== rows[0].nights) };
  };
  // The most rooms of one type that are wanted on the same night, for each row (rooms of the same type whose stays overlap are all needed at once).
  // Compare it with the rooms free for that row's own dates.
  const needs = (rows) => rows.map((r) => {
    if (!r.ci || !r.co) return 0;
    let most = 0;
    for (let d = r.ci; d < r.co; d = addDays(d, 1)) most = Math.max(most, rows.reduce((s, x) => s + (x.type === r.type && x.ci && x.co && x.ci <= d && d < x.co ? x.qty : 0), 0));
    return most;
  });

  // the rooms booked with this one (sql/045 group, or one website booking), this one included
  const group = (b, all) => {
    const rooms = (all || []).filter((x) => x.id !== b.id && ((b.groupId && x.groupId === b.groupId) || (b.webRef && x.webRef === b.webRef)));
    return [b].concat(rooms);
  };
  const money = (rooms) => {
    const sum = (k) => Math.round(rooms.reduce((s, x) => s + (Number(x[k]) || 0), 0) * 100) / 100;
    const total = sum('total'), paid = sum('paid');
    return { total, paid, balance: Math.max(0, Math.round((total - paid) * 100) / 100) };
  };
  // The guest slip: rooms that are the same in every way a guest cares about (type, room number, dates, price) are one line with their
  // references listed; anything different is its own line. slipShared is the dates every room has in common, or null when they differ.
  const slipLines = (rooms) => {
    const seen = new Map(), out = [];
    (rooms || []).forEach((x) => {
      const key = [x.type, x.roomNo || '', x.in, x.out, x.listRate, x.total].join('|');
      let g = seen.get(key);
      if (!g) { g = { type: x.type, roomNo: x.roomNo || '', in: x.in, out: x.out, nights: x.nights, listRate: Number(x.listRate) || 0, discount: x.discount || 0, qty: 0, total: 0, refs: [] }; seen.set(key, g); out.push(g); }
      g.qty += 1; g.total = Math.round((g.total + (Number(x.total) || 0)) * 100) / 100; g.refs.push(x.ref);
    });
    return out.map((g) => Object.assign(g, { gross: Math.round(g.listRate * g.nights * g.qty * 100) / 100 }));
  };
  const slipShared = (rooms) => {
    const r = rooms || [];
    return r.length && r.every((x) => x.in === r[0].in && x.out === r[0].out) ? { in: r[0].in, out: r[0].out, nights: r[0].nights } : null;
  };

  // The list on the Bookings page. "Today first" reads top to bottom as: past check-out, should have arrived, arriving today, in house,
  // coming up, checked out. Within the same day the newest booking is on top.
  const SHELVES = [['overdue', 'Past check-out'], ['missed', 'Not checked in yet'], ['arriving', 'Arriving today'], ['inhouse', 'In house'], ['coming', 'Coming up'], ['done', 'Checked out']];
  const shelf = (b, today, late) => (b.stage >= 4 ? 'done' : late ? 'overdue' : b.stage >= 2 ? 'inhouse' : b.in < today ? 'missed' : b.in === today ? 'arriving' : 'coming');
  const bookedMs = (b) => Date.parse(b.created || '') || 0;
  const newest = (a, b) => bookedMs(b) - bookedMs(a) || a.in.localeCompare(b.in);
  const todayFirst = (today, isLate) => {
    const rank = SHELVES.map((s) => s[0]);
    return (a, b) => {
      const sa = shelf(a, today, isLate(a)), sb = shelf(b, today, isLate(b));
      if (sa !== sb) return rank.indexOf(sa) - rank.indexOf(sb);
      const day = sa === 'done' ? b.out.localeCompare(a.out) : sa === 'inhouse' || sa === 'overdue' ? a.out.localeCompare(b.out) : sa === 'missed' ? b.in.localeCompare(a.in) : a.in.localeCompare(b.in);
      return day || bookedMs(b) - bookedMs(a);
    };
  };

  // a manager or the owner undoes any payment; front desk only one they recorded themselves today (the database enforces it)
  const canUndo = (p, me, today) => !!me && (['manager', 'owner', 'admin'].includes(me.role) || (!!p.by && p.by.toLowerCase() === String(me.email || '').toLowerCase() && p.day === today));

  // how money came in, in the words the desk uses
  const METHOD_NAMES = { cash: 'Cash', transfer: 'Bank transfer', 'bank transfer': 'Bank transfer', pos: 'POS / card', flutterwave: 'Flutterwave', other: 'Other' };
  const methodName = (m) => METHOD_NAMES[String(m || '').toLowerCase()] || String(m || '');
  const paidWith = (b) => [...new Set((b.payments || []).filter((p) => p.amount > 0 && p.method).map((p) => methodName(p.method)))].join(' and ');

  // What the guest chose on the hotel's own website (sql/044). The website cannot prove a payment, so it stays unconfirmed until money
  // is recorded on this stay or on another room of the same website booking (`all` is the list of stays). null: not a website payment.
  const WEB_PAY = { flutterwave: { name: 'Flutterwave', method: 'flutterwave' }, bank_transfer: { name: 'Bank transfer', method: 'transfer' } };
  const website = (b, all) => {
    const w = WEB_PAY[b.webPay];
    if (!w) return null;
    const rooms = [b].concat((all || []).filter((x) => x.id !== b.id && b.webRef && x.webRef === b.webRef));
    const confirmed = rooms.reduce((s, x) => s + (Number(x.paid) || 0), 0) > 0;
    const elsewhere = confirmed && !(Number(b.paid) > 0);
    const proof = /^https:\/\//i.test(b.webProof || '') ? b.webProof : '';
    const ref = b.webRef || '';
    const text = elsewhere ? 'The payment for this website booking is recorded on another of its rooms.'
      : confirmed ? ''
      : b.webPay === 'flutterwave' ? `The website says this was paid by Flutterwave, but nobody has confirmed it. Search Flutterwave for ${ref}, then record the payment.`
        : `The guest chose bank transfer on the website, but nobody has confirmed it. Check the bank account${proof ? ' and their receipt' : ''}, then record the payment. Website reference ${ref}.`;
    return { name: w.name, method: w.method, ref, proof, confirmed, text };
  };

  // the one sentence a desk person needs about the stay code, and who it applies to
  const note = (b) => {
    if (b.stage >= 4) return { tone: 'done', text: 'This stay is over, so its stay code no longer works.' };
    if (b.linked === false) return { tone: 'warn', text: 'This guest is not on Telegram, so there is no stay code. Check their ID and reference ' + b.ref + ' instead.' };
    return { tone: 'info', text: 'The stay code goes to the guest on Telegram from the day they check in. Ask for it before handing over a key.' };
  };

  // the vertical checklist: a thanked stay is finished, so every step is done
  const steps = (b) => STEPS.map((label, i) => {
    const state = b.stage >= 5 ? 'done' : i < b.stage ? 'done' : i === b.stage ? 'now' : 'todo';
    return { label, state, tag: state === 'now' ? 'Now' : state === 'done' ? 'Done' : '' };
  });

  // The hotel's checkout time as minutes after midnight, read from free text: "12:00 noon", "11am", "2 PM", "midday". Noon when it cannot be read.
  // (The same reading is in execution/telegram_booking_js/overdue_compose.js, which tells the staff group; both are tested on one table.)
  const deadlineMinutes = (text) => {
    const m = /(\d{1,2})(?:[:.](\d{2}))?\s*(a\.?m\.?|p\.?m\.?|noon|midday)?/i.exec(String(text || ''));
    if (!m) return 720;
    let h = Number(m[1]); const min = m[2] ? Number(m[2]) : 0, w = (m[3] || '').toLowerCase().replace(/\./g, '');
    if (w === 'pm' && h < 12) h += 12;
    if (w === 'am' && h === 12) h = 0;
    return h > 23 || min > 59 ? 720 : h * 60 + min;
  };
  const minutesOf = (hhmm) => { const m = /^(\d{1,2}):(\d{2})/.exec(String(hhmm || '')); return m ? Number(m[1]) * 60 + Number(m[2]) : 0; };
  const GRACE = 30;                                            // minutes after the checkout time before a guest counts as overdue
  // a guest still checked in (stage 2 or 3) whose checkout day has passed, or whose checkout time (plus the grace) has passed today
  const overdue = (b, today, nowMinutes, deadline) => b.stage >= 2 && b.stage < 4 && (b.out < today || (b.out === today && nowMinutes >= deadline + GRACE));

  // the row after the selected one, for the arrow keys (stays on the ends)
  const neighbour = (ids, current, delta) => {
    if (!ids.length) return null;
    const i = ids.indexOf(current);
    if (i < 0) return ids[0];
    return ids[Math.max(0, Math.min(ids.length - 1, i + delta))];
  };

  // the selection must always be a stay that is on screen: keep it if it still is, else the first one
  const keepSelection = (ids, current) => (ids.includes(current) ? current : ids[0] || null);

  // Which of a type's room numbers can be given for [ci, co). Taken: a booked or checked-in stay holds it on one of those nights (the same
  // rule as the database). leaving: free for these nights, but the guest before has not left yet.
  const roomState = (numbers, bookings, ci, co, exceptId) => (numbers || []).map((no) => {
    const here = (bookings || []).filter((b) => b.roomNo === no && b.id !== exceptId && (b.status === 'booked' || b.status === 'checked_in'));
    const clash = ci && co ? here.find((b) => b.in < co && b.out > ci) : null;
    if (clash) return { no, taken: true, guest: clash.guest, id: clash.id, status: clash.status, until: clash.out };
    const before = here.find((b) => b.status === 'checked_in' && b.out <= ci);
    return { no, taken: false, leaving: before ? before.guest : '', id: before ? before.id : '' };
  });

  const api = { roomState, SHELVES, shelf, newest, todayFirst, STEPS, primary, pay, addDays, nightsBetween, discounted, quote, needs, slipLines, slipShared, group, money, canUndo, methodName, paidWith, website, note, steps, neighbour, keepSelection, deadlineMinutes, minutesOf, overdue, GRACE };
  if (typeof module !== 'undefined' && module.exports) module.exports = api; else root.AlejoStay = api;
})(typeof window !== 'undefined' ? window : globalThis);
