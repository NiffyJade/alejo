/* Alejo dashboard: manage bookings (Bookings page, signed-in staff only).
   New booking, a panel per stay (room number, payments, check in / check out, cancel) and blocked rooms.
   Every change calls a database function through Alejo.manage (see live.js and sql/017_manage_bookings.sql); the database decides whether
   a room is really free, so the desk, the Telegram bot and the phone line can never double-book each other.
   Signed out, the public sample dashboard stays read-only and this file does nothing. */
(async () => {
  'use strict';
  if (!document.body || document.body.dataset.page !== 'bookings') return;
  if (window.AlejoReady) await window.AlejoReady;
  const A = window.Alejo, FD = window.FD;
  if (!A || !A.live || !A.manage) return;

  const $ = (s, r = document) => r.querySelector(s);
  const h = (tag, attrs, ...kids) => {
    const el = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs || {})) {
      if (v === false || v == null) continue;
      if (k === 'class') el.className = v;
      else if (k === 'text') el.textContent = v;
      else if (k === 'value') el.value = v;
      else if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
      else el.setAttribute(k, v === true ? '' : v);
    }
    for (const kid of kids.flat(Infinity)) if (kid != null && kid !== false) el.append(kid.nodeType ? kid : document.createTextNode(kid));
    return el;
  };
  const addDays = (s, n) => new Date(Date.parse(s) + n * 86400000).toISOString().slice(0, 10);
  const today = () => FD.NOW.date;
  const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;
  const say = (t) => { const s = $('#mstatus'); s.textContent = ''; setTimeout(() => { s.textContent = t; }, 40); };

  /* ---------- the dialog ---------- */
  const dlg = $('#mdlg'), body = $('#mbody'), title = $('#mdt');
  const show = (t, ...nodes) => { title.textContent = t; body.replaceChildren(...nodes.filter(Boolean)); if (!dlg.open) dlg.showModal(); };   // filter: a missing optional part must not print as "null"
  $('#mclose').addEventListener('click', () => dlg.close());
  dlg.addEventListener('click', (e) => { if (e.target === dlg) dlg.close(); });

  const field = (label, control, hint) => h('label', { class: 'mfield' }, h('span', { text: label }), control, hint ? h('small', { text: hint }) : null);
  const input = (attrs) => h('input', Object.assign({ class: 'minput' }, attrs));
  const select = (options, value) => h('select', { class: 'minput' }, options.map(([v, t]) => h('option', Object.assign({ value: v, text: t }, v === value ? { selected: true } : {}))));
  const METHODS = [['', 'How was it paid?'], ['cash', 'Cash'], ['transfer', 'Bank transfer'], ['pos', 'POS / card'], ['flutterwave', 'Flutterwave'], ['other', 'Other']];

  // runs an action on a button: disables it meanwhile and shows the error (if any) in the dialog
  const busy = (btn, on) => { btn.disabled = on; btn.setAttribute('aria-busy', String(on)); };
  // discounts (sql/036): a percentage off the nightly price, rounded to the whole naira a night; the total is nights x that price
  const pct = (n) => String(Number(n)).replace(/\.0+$/, '');
  const netRate = (rate, d) => Math.round(rate * (1 - (Number(d) || 0) / 100));
  const priceText = (rate, nights, d, paid) => {
    if (!rate || !nights) return '';
    d = Math.min(100, Math.max(0, Number(d) || 0));
    const list = rate * nights, net = netRate(rate, d), total = net * nights;
    let t = `${plural(nights, 'night', 'nights')} × ${FD.naira(rate)} = ${FD.naira(list)}.`;
    if (d > 0) t += ` ${pct(d)}% off: ${FD.naira(net)} a night, ${FD.naira(total)} in all (${FD.naira(list - total)} less).`;
    if (paid > 0) t += paid > total ? ` They are paying ${FD.naira(paid - total)} more than the total.` : paid === total ? ' Paid in full.' : ` Balance ${FD.naira(total - paid)}.`;
    return t;
  };
  const ST = window.AlejoStay;
  // two boxes for one discount: type the agreed price a night and the percentage fills in, or the other way round (sql/045)
  const discountPair = (getList, onChange, startMode, startValue) => {
    const price = input({ type: 'number', min: '0', step: 'any', inputmode: 'decimal', placeholder: 'Optional', 'aria-label': 'Agreed price a night in naira' });
    const percent = input({ type: 'number', min: '0', max: '100', step: 'any', inputmode: 'decimal', placeholder: '0', 'aria-label': 'Discount in percent' });
    let mode = startMode || 'percent';
    (mode === 'price' ? price : percent).value = startValue == null ? '' : String(startValue);
    const value = () => (mode === 'price' ? price.value : percent.value);
    const mirror = () => {                                       // fill in the box that was not typed in
      const d = ST.discounted(getList(), mode, value()), blank = value() === '' || !d.ok;
      if (mode === 'price') percent.value = blank ? '' : String(d.percent);
      else price.value = blank || !(d.percent > 0) ? '' : String(d.rate);
    };
    price.addEventListener('input', () => { mode = 'price'; mirror(); onChange(); });
    percent.addEventListener('input', () => { mode = 'percent'; mirror(); onChange(); });
    mirror();
    return { price, percent, mirror, mode: () => mode, value, set: (m, v) => { mode = m; (m === 'price' ? price : percent).value = v == null ? '' : String(v); mirror(); } };
  };
  const link = (text, onclick, label) => h('button', { class: 'mlink', type: 'button', text, 'aria-label': label || false, onclick });
  const stamp = (iso) => new Date(iso).toLocaleString('en-GB', { timeZone: ((A.hotel && A.hotel() && A.hotel().timezone) || 'Africa/Lagos'), day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' });
  // one recorded payment, with Undo for whoever may undo it
  const payRow = (p, undo) => h('div', { class: 'mpay' },
    h('span', {}, `${p.amount < 0 ? 'Refund ' : ''}${FD.naira(Math.abs(p.amount))}`, h('small', { text: [ST.methodName(p.method), p.note].filter(Boolean).map((x) => ' ' + x).join(' ·') })),
    h('span', { class: 'mpay-end' }, h('small', { text: stamp(p.at) }), ST.canUndo(p, A.me, today()) ? link('Undo', undo, `Undo the ${p.amount < 0 ? 'refund' : 'payment'} of ${FD.naira(Math.abs(p.amount))}`) : null));
  const money0 = (v) => Math.round(v * 100) / 100;

  // an early arrival: checking in makes the stay start today (sql/034), with the extra nights at the price the booking was sold at
  const nightsTo = (from, to) => Math.round((Date.parse(to + 'T00:00:00Z') - Date.parse(from + 'T00:00:00Z')) / 86400000);
  const earlyAsk = (b) => {
    const extra = nightsTo(today(), b.in), rate = b.nights ? money0(b.total / b.nights) : 0;
    return `${b.guest} is booked from ${FD.fmtDay(b.in)}. Check them in today?\n\nThe stay will start today: ${extra} more night${extra === 1 ? '' : 's'}` +
      (rate ? ` at ${FD.naira(rate)} (${FD.naira(rate * extra)} more)` : '') + '.';
  };
  // an early departure: checking out makes the stay end today (sql/035), so the nights not used are not charged; payments stay as they are
  const checkoutAsk = (b) => {
    const rate = b.nights ? money0(b.total / b.nights) : 0, paid = b.paid || 0;
    const used = Math.max(1, nightsTo(b.in, today())), fewer = b.out > today() ? Math.max(0, b.nights - used) : 0;
    const total = fewer ? rate * used : b.total, owed = Math.max(0, total - paid), over = Math.max(0, paid - total);
    if (!fewer) return owed > 0 ? `${b.guest} still owes ${FD.naira(owed)}. Check them out anyway?` : null;
    return `${b.guest} is booked until ${FD.fmtDay(b.out)}. Check them out today?\n\nThe stay will end today: ${fewer} night${fewer === 1 ? '' : 's'} fewer, ` +
      `so the stay comes to ${FD.naira(total)}.` + (owed > 0 ? ` They still owe ${FD.naira(owed)}.` : '') +
      (over > 0 ? ` They have paid ${FD.naira(over)} more than that: your refund policy decides what happens to it.` : '');
  };
  const checkedOut = (b, r) => (r && r.nights_removed > 0
    ? `${b.guest} is checked out. The stay now ends today: ${r.nights_removed} night${r.nights_removed === 1 ? '' : 's'} fewer.`
    : `${b.guest} is checked out.`);
  const checkedIn = (b, r) => (r && r.nights_added > 0
    ? `${b.guest} is checked in. The stay now starts today: ${r.nights_added} more night${r.nights_added === 1 ? '' : 's'}.`
    : `${b.guest} is checked in.`);
  // several rooms of one booking at once: the database moves each room by the same rules as one by one and reports any it could not
  const roomWord = (n) => `${n} room${n === 1 ? '' : 's'}`;
  const bulkStatus = async (btn, b) => {
    const out = btn.dataset.act === 'checkout', ids = btn.dataset.sids.split(','), rooms = ids.map((id) => FD.bookings.find((x) => x.id === id)).filter(Boolean);
    if (!rooms.length) return;
    if (out) {
      const owed = ST.money(ST.group(b, FD.bookings)).balance, early = rooms.filter((x) => x.out > today()).length;
      const lines = [`Check out ${roomWord(rooms.length)} for ${b.guest}?`];
      if (early) lines.push(`${roomWord(early)} ${early === 1 ? 'is' : 'are'} booked beyond today. ${early === 1 ? 'That stay' : 'Those stays'} will end today and the nights not used are not charged.`);
      if (owed > 0) lines.push(`The booking still owes ${FD.naira(owed)}.`);
      if (!confirm(lines.join('\n\n'))) return;
    } else {
      const early = rooms.filter((x) => x.in > today()).length;
      if (!confirm(`Check in ${roomWord(rooms.length)} for ${b.guest}?` + (early ? `\n\n${roomWord(early)} ${early === 1 ? 'is' : 'are'} booked for a later day. ${early === 1 ? 'That stay' : 'Those stays'} will start today, with the extra nights at the price it was sold at.` : ''))) return;
    }
    busy(btn, true);
    try {
      const r = await A.manage.statusMany(ids, out ? 'checkout' : 'checkin');
      const word = out ? 'Checked out' : 'Checked in', bad = (r.failed || []).length;
      const why = bad ? [...new Set(r.failed.map((f) => f.text || f.reason))].join('; ') : '';
      say(!bad ? `${word} ${roomWord(r.done)} for ${b.guest}.` : r.done ? `${word} ${r.done} of ${ids.length} rooms for ${b.guest}. ${roomWord(bad)} could not be done: ${why}.` : `Nothing changed: ${why}.`);
      await A.refresh();
    } catch (err) { say(err.message || 'That did not work.'); busy(btn, false); }
  };
  const run = async (btn, errEl, fn) => {
    errEl.textContent = ''; busy(btn, true);
    try { await fn(); } catch (e) { errEl.textContent = e.message || 'That did not work.'; } finally { busy(btn, false); }
  };

  // Cancel (a real cancellation) and Delete (entered by mistake): a manager or the owner only, which the database enforces too.
  // list: the booking and any rooms booked with it, this one first. Returns the buttons and the boxes they open.
  const endings = ({ list, thing, err, canCancel, cancel, remove }) => {
    if (!A.can('manager')) return { buttons: [], boxes: [] };
    const boxes = [], buttons = [];
    const paidOn = (rows) => money0(rows.reduce((s, x) => s + (x.paid || 0), 0));
    const which = (rows) => {
      if (rows.length < 2) return null;
      const s = select([['one', 'This room only'], ['all', `All ${rows.length} rooms`]]); s.setAttribute('aria-label', 'Which rooms');
      return s;
    };
    const add = (label, kids, first) => {
      const box = h('div', { class: 'msec', hidden: true }, kids);
      const btn = h('button', { class: 'btn line', type: 'button', text: label, 'aria-expanded': 'false' });
      btn.addEventListener('click', () => {
        const open = box.hidden;
        boxes.forEach((x) => { x.hidden = true; }); buttons.forEach((x) => x.setAttribute('aria-expanded', 'false'));
        box.hidden = !open; btn.setAttribute('aria-expanded', String(open));
        if (open) first.focus();
      });
      boxes.push(box); buttons.push(btn);
    };

    const live = list.filter(canCancel);
    if (live.length && live[0] === list[0]) {
      const sel = which(live), hint = h('p', { class: 'mhint' });
      const money = select([['', 'What happens to the money paid?'], ['refund', 'It is refunded to the guest'], ['keep', 'The hotel keeps it']]); money.setAttribute('aria-label', 'What happens to the money paid');
      const reason = input({ type: 'text', maxlength: 200, 'aria-label': 'Reason for cancelling', placeholder: 'Reason (optional), for example guest called' });
      const all = () => !!sel && sel.value === 'all';
      const paid = () => paidOn(all() ? live : [list[0]]);
      const sync = () => {
        money.hidden = !(paid() > 0);
        hint.textContent = `This frees the ${thing}${all() ? 's' : ''} and takes the value off Earnings.${paid() > 0 ? ` ${FD.naira(paid())} has been paid: a refund comes off the money received, money the hotel keeps still counts.` : ''} The guest is not told automatically.`;
      };
      if (sel) sel.addEventListener('change', sync);
      sync();
      const yes = h('button', { class: 'btn danger', type: 'button', text: 'Yes, cancel this booking' });
      yes.addEventListener('click', () => run(yes, err, async () => {
        if (paid() > 0 && !money.value) throw new Error('Choose what happens to the money paid.');
        await cancel(reason.value, paid() > 0 && money.value === 'refund', all());
      }));
      add('Cancel booking', [hint, sel, money, reason, h('div', { class: 'mact' }, yes)], reason);
    }

    const sel = which(list), hint = h('p', { class: 'mhint' });
    const reason = input({ type: 'text', maxlength: 200, 'aria-label': 'Reason for deleting', placeholder: 'Reason (optional), for example entered twice' });
    const all = () => !!sel && sel.value === 'all';
    const sync = () => {
      const paid = paidOn(all() ? list : [list[0]]);
      hint.textContent = `Only for a booking entered by mistake. It is removed completely${paid ? `, and the ${FD.naira(paid)} recorded on it comes off Earnings` : ' and comes off Earnings'}. You cannot undo this from the dashboard. The activity log keeps your name.`;
    };
    if (sel) sel.addEventListener('change', sync);
    sync();
    const yes = h('button', { class: 'btn danger', type: 'button', text: 'Yes, delete it' });
    yes.addEventListener('click', () => run(yes, err, async () => { await remove(reason.value, all()); }));
    add('Delete booking', [hint, sel, reason, h('div', { class: 'mact' }, yes)], reason);
    return { buttons, boxes };
  };
  const done = async (msg) => { await A.refresh(); say(msg); if (dlg.open) dlg.close(); };

  // free rooms for a date range, shown under a form and kept current as the dates change
  const availabilityHint = (getRange) => {
    const el = h('p', { class: 'mhint', 'aria-live': 'polite' });
    let seq = 0;
    const update = async () => {
      const n = ++seq, [ci, co] = getRange();
      if (!ci || !co || co <= ci) { el.textContent = ''; return; }
      try {
        const rows = await A.manage.availability(ci, co);
        if (n === seq) el.textContent = 'Free for these dates: ' + rows.map((r) => `${r.room_type} ${r.free}`).join(', ') + '.';
      } catch (e) { if (n === seq) el.textContent = ''; }
    };
    return { el, update };
  };

  /* ---------- new booking ---------- */
  const openNew = (prefill) => {
    const t0 = today(), MAX_NIGHTS = 90, BACK_DAYS = 7, tBack = addDays(t0, -BACK_DAYS);   // a stay that began up to a week ago can still be written down (sql/056)
    let picked = null;                                              // a returning guest chosen from the search (sql/037)
    let touched = false;                                            // the desk has chosen for themselves whether the guest is here or has left
    const f = {
      find: input({ type: 'search', autocomplete: 'off', placeholder: 'Type a name or phone number', 'aria-label': 'Find a returning guest' }),
      name: input({ type: 'text', required: true, maxlength: 80, autocomplete: 'off' }),
      phone: input({ type: 'tel', inputmode: 'tel', autocomplete: 'off', placeholder: '0803 000 0000' }),
      ci: input({ type: 'date', required: true, min: tBack, value: t0 }),
      nights: input({ type: 'number', required: true, min: '1', max: String(MAX_NIGHTS), step: '1', value: '1', inputmode: 'numeric' }),
      co: input({ type: 'date', required: true, min: addDays(t0, 1), value: addDays(t0, 1) }),
      source: select([['walk-in', 'Walk-in'], ['phone', 'Phone call'], ['booking.com', 'Booking.com'], ['online', 'Online or another platform'], ['other', 'Other']]),
      room: input({ type: 'text', maxlength: 20, autocomplete: 'off', placeholder: 'Optional, for example 204' }),
      now: h('input', { type: 'checkbox' }),
      left: h('input', { type: 'checkbox' }),
      paid: input({ type: 'number', min: '0', step: 'any', placeholder: '0', inputmode: 'decimal' }),
      method: select(METHODS),
      dreason: input({ type: 'text', maxlength: 200, autocomplete: 'off', placeholder: 'Optional, for example regular guest' }),
    };
    const nowRow = h('label', { class: 'mcheck' }, f.now, 'The guest is here now: check them in');
    const leftRow = h('label', { class: 'mcheck', hidden: true }, f.left, 'The guest has already left: record them as checked out');
    const lateNote = h('p', { class: 'mhint', hidden: true, text: 'This stay began before today. It is saved with its real dates and marked as entered late, which the manager can see.' });
    // Whether the guest is here or gone: a stay that began before today is ticked for the desk (gone if its check-out day has passed), until they choose.
    const syncState = () => {
      const started = !!f.ci.value && f.ci.value <= t0, past = !!f.ci.value && f.ci.value < t0;
      const own = lines.some((l) => l.nights.value !== '' || l.arrives.value !== '');
      const over = started && !!f.co.value && f.co.value <= t0 && !own;
      if (!touched) { f.left.checked = past && over; f.now.checked = past && !f.left.checked; }
      leftRow.hidden = !over; if (leftRow.hidden) f.left.checked = false;
      nowRow.hidden = !started || f.left.checked; if (nowRow.hidden) f.now.checked = false;
      lateNote.hidden = !past;
    };
    f.now.addEventListener('change', () => { touched = true; syncState(); });
    f.left.addEventListener('change', () => { touched = true; syncState(); });
    const part = (title, ...kids) => h('section', { class: 'mpart' }, h('h3', { text: title }), kids);
    // Free rooms, kept current as the dates or rooms change. When every room has the booking's dates it is one line for all room types;
    // when some have their own dates it checks each room line on its own dates (rooms of a type that overlap are counted together).
    const avail = (() => {
      const el = h('p', { class: 'mhint', 'aria-live': 'polite', style: 'white-space:pre-line' });
      let seq = 0, timer = null;
      const run = async () => {
        const n = ++seq, q = quoteNow(), rows = q.rows.filter((r) => r.qty > 0 && r.ci && r.co);
        if (!rows.length || !q.rows.every((r) => r.nightsOk && r.checkInOk)) { el.textContent = ''; return; }
        try {
          const keys = [...new Set(rows.map((r) => r.ci + '|' + r.co))], got = {};
          await Promise.all(keys.map(async (k) => { got[k] = await A.manage.availability(...k.split('|')); }));
          if (n !== seq) return;
          if (!q.mixed) { el.textContent = 'Free for these dates: ' + got[keys[0]].map((r) => `${r.room_type} ${r.free}`).join(', ') + '.'; return; }
          const need = ST.needs(q.rows);
          el.textContent = q.rows.map((r, i) => {
            if (r.qty < 1 || !r.ci || !r.co) return '';
            const free = (got[r.ci + '|' + r.co].find((x) => x.room_type === r.type) || {}).free || 0;
            return `${r.type}, ${FD.fmtDay(r.ci)} to ${FD.fmtDay(r.co)}: ${free} free, ${need[i]} wanted${need[i] > free ? '. Not enough rooms.' : '.'}`;
          }).filter(Boolean).join('\n');
        } catch (e) { if (n === seq) el.textContent = ''; }
      };
      return { el, update: () => { clearTimeout(timer); timer = setTimeout(run, 200); } };
    })();
    const price = h('p', { class: 'mprice', 'aria-live': 'polite' });
    const results = h('div', { class: 'mresults' });
    const chip = h('p', { class: 'mchip', hidden: true });
    const reasonField = field('Reason for the discount', f.dreason);
    const roomField = field('Room number', f.room);
    const err = h('p', { class: 'merr', role: 'alert' });
    const submit = h('button', { class: 'btn', type: 'submit', text: 'Create booking' });

    // one line per room type: how many rooms, and the price they pay
    const lines = [], box = h('div', { class: 'mrooms' });
    const listOf = (name) => (FD.roomTypes.find((r) => r.name === name) || {}).rate || 0;
    const quoteNow = () => ST.quote(lines.map((l) => ({ type: l.type.value, qty: l.qty.value, mode: l.d.mode(), value: l.d.value(), nights: l.nights.value, checkIn: l.arrives.value })), FD.roomTypes, Number(f.nights.value) || 0, f.ci.value);
    const updatePrice = () => {
      const q = quoteNow(), paid = Number(f.paid.value) || 0;
      const out = q.rows.filter((r) => r.qty > 0 && (!r.nightsOk || r.nights > 0)).map((r) => !r.nightsOk ? `${r.type}: the nights must be a whole number from 1 to 90, or blank to stay as long as the booking.`
        : !r.checkInOk ? `${r.type}: choose the day these rooms arrive, or leave it blank for the booking's check-in.`
        : !r.ok ? `${r.type}: the price must be from 0 to ${FD.naira(r.list)} a night.`
        : `${r.qty} × ${r.type}, ${plural(r.nights, 'night', 'nights')} × ${FD.naira(r.rate)} = ${FD.naira(r.total)}${r.rate < r.list ? ` (${pct(r.percent)}% off ${FD.naira(r.list)})` : ''}${r.own && r.ci && r.co ? `, ${FD.fmtDay(r.ci)} to ${FD.fmtDay(r.co)}` : ''}`);
      if (out.length && q.ok) {
        if (q.rooms > 1) out.push(`Total for ${q.rooms} rooms: ${FD.naira(q.total)}.`);
        if (paid > 0) out.push(paid > q.total ? `They are paying ${FD.naira(money0(paid - q.total))} more than the total.` : paid === q.total ? 'Paid in full.' : `Balance ${FD.naira(money0(q.total - paid))}.`);
      }
      price.textContent = out.join('\n');
      q.rows.forEach((r, i) => {
        const l = lines[i];
        l.priceNote.textContent = r.ok && r.list ? `${FD.naira(r.rate)} a night${r.rate < r.list ? `, instead of ${FD.naira(r.list)}` : ''}` : '';
        l.datesNote.textContent = r.ci && r.co && r.nightsOk && r.checkInOk ? `Arrives ${FD.fmtDay(r.ci)}, leaves ${FD.fmtDay(r.co)} (${plural(r.nights, 'night', 'nights')}).` : '';
      });
      reasonField.hidden = !q.rows.some((r) => r.ok && r.rate < r.list);
      roomField.hidden = q.rooms > 1;                              // with several rooms, each number is set on its own stay
      submit.textContent = q.rooms > 1 ? `Create booking for ${q.rooms} rooms` : 'Create booking';
      syncState();
      avail.update();
    };
    const addLine = () => {
      const type = select(FD.roomTypes.map((r) => [r.name, `${r.name}, ${FD.naira(r.rate)}`]));
      const qty = input({ type: 'number', required: true, min: '1', max: '30', step: '1', value: '1', inputmode: 'numeric' });
      const nights = input({ type: 'number', min: '1', max: String(MAX_NIGHTS), step: '1', inputmode: 'numeric', 'aria-label': 'How many nights these rooms stay' });
      const arrives = input({ type: 'date', min: tBack, 'aria-label': 'Day these rooms arrive' });
      const d = discountPair(() => listOf(type.value), () => updatePrice());
      const line = { type, qty, nights, arrives, d, priceNote: h('span', {}), datesNote: h('small', { class: 'mhint' }) };
      // rare cases stay out of sight until asked for; closing one puts the room back on the booking's dates or the normal price
      const datesBtn = link('Different dates for this room', () => line.setDates(true));
      const priceBtn = link('Change the price', () => line.setPrice(true));
      const datesPanel = h('div', { class: 'mpanel', hidden: true }, h('div', { class: 'mgrid' }, field('This room arrives', arrives, 'Leave blank for the booking check-in.'), field('Stays (nights)', nights, 'Leave blank for the booking nights.')),
        line.datesNote, link('Same dates as the booking', () => line.setDates(false)));
      const pricePanel = h('div', { class: 'mpanel', hidden: true }, h('div', { class: 'mgrid' }, field('Agreed price a night (₦)', d.price), field('Discount (%)', d.percent)),
        link('Use the normal price', () => line.setPrice(false)));
      line.setDates = (on) => { datesPanel.hidden = !on; datesBtn.hidden = on; if (on) arrives.focus(); else { arrives.value = ''; nights.value = ''; } updatePrice(); };
      line.setPrice = (on) => { pricePanel.hidden = !on; priceBtn.hidden = on; if (on) d.price.focus(); else d.set('percent', ''); updatePrice(); };
      line.remove = link('Remove this room', () => { lines.splice(lines.indexOf(line), 1); line.el.remove(); lines[0].remove.hidden = lines.length < 2; updatePrice(); });
      line.el = h('div', { class: 'mroom' },
        h('div', { class: 'mroom-main' }, field('Room type', type), field('Rooms', qty)),
        h('p', { class: 'mroom-price' }, line.priceNote),
        h('div', { class: 'mroom-opts' }, datesBtn, priceBtn, line.remove),
        datesPanel, pricePanel);
      type.addEventListener('change', () => { d.mirror(); updatePrice(); });
      qty.addEventListener('input', updatePrice);
      nights.addEventListener('input', updatePrice);
      arrives.addEventListener('input', updatePrice);
      lines.push(line); box.append(line.el);
      lines.forEach((l) => { l.remove.hidden = lines.length < 2; });
      return line;
    };

    // check-in, nights and check-out move together: change any one and the others follow
    const sync = (from) => {
      if (!f.ci.value) { updatePrice(); return; }
      if (from === 'co' && f.co.value) f.nights.value = String(Math.min(MAX_NIGHTS, Math.max(1, nightsTo(f.ci.value, f.co.value))));
      const n = Math.min(MAX_NIGHTS, Math.floor(Number(f.nights.value) || 0));
      if (n >= 1) f.co.value = addDays(f.ci.value, n);
      f.co.min = addDays(f.ci.value, 1);
      syncState();
      avail.update(); updatePrice();
    };
    f.ci.addEventListener('change', () => sync('ci'));
    f.co.addEventListener('change', () => sync('co'));
    f.nights.addEventListener('input', () => sync('nights'));
    f.paid.addEventListener('input', () => updatePrice());

    const clearPick = () => { picked = null; chip.hidden = true; };
    const pick = (g) => {
      picked = g; f.name.value = g.name; f.phone.value = g.phone ? String(g.phone).replace(/^\+234/, '0') : '';
      const first = lines[0];
      if (g.last_room_type && FD.roomTypes.some((r) => r.name === g.last_room_type)) first.type.value = g.last_room_type;
      first.d.set('percent', Number(g.usual_discount) > 0 ? pct(g.usual_discount) : '');
      first.setPrice(Number(g.usual_discount) > 0);
      chip.hidden = false;
      chip.replaceChildren(`Booking for ${g.name}, a returning guest${g.stays ? ` (${plural(g.stays, 'stay', 'stays')})` : ''}.${g.notes ? ' Note: ' + g.notes + '.' : ''} `,
        link('Not them', clearPick));
      results.replaceChildren(); f.find.value = '';
      updatePrice();
    };
    f.name.addEventListener('input', () => { if (picked && f.name.value.trim() !== picked.name) clearPick(); });   // a different name is a different guest
    let timer = null, seq = 0;
    f.find.addEventListener('input', () => {
      clearTimeout(timer);
      const q = f.find.value.trim();
      if (q.length < 2) { results.replaceChildren(); return; }
      timer = setTimeout(async () => {
        const n = ++seq;
        try {
          const rows = await A.guests.find(q);
          if (n !== seq) return;
          results.replaceChildren(...(rows.length ? rows.slice(0, 6).map((g) => h('button', { class: 'mresult', type: 'button', onclick: () => pick(g) },
            h('b', { text: g.name }),
            h('small', { text: [g.phone, g.stays ? plural(g.stays, 'stay', 'stays') : 'no stays yet', g.last_room_type ? 'usually ' + g.last_room_type : '', Number(g.usual_discount) > 0 ? pct(g.usual_discount) + '% off usually' : ''].filter(Boolean).join(' · ') })))
            : [h('p', { class: 'mhint', text: 'No guest found. Fill in the details below to add them as a new guest.' })]));
        } catch (e) { if (n === seq) results.replaceChildren(); }
      }, 220);
    });

    const form = h('form', { class: 'msec', novalidate: false, onsubmit: (e) => {
      e.preventDefault();
      run(submit, err, async () => {
        const q = quoteNow(), bad = q.rows.find((r) => !r.ok);
        const oddDays = q.rows.find((r) => !r.nightsOk || !r.checkInOk);
        if (oddDays) throw new Error(`Check the dates of ${oddDays.type}: the nights are a whole number from 1 to 90 and the arrival is a real day, or leave them blank for the booking's dates.`);
        if (bad) throw new Error(`Check the price of ${bad.type}: it must be from 0 to ${FD.naira(bad.list)} a night.`);
        const rooms = lines.map((l) => {
          const v = l.d.value(), o = { type: l.type.value, qty: Math.floor(Number(l.qty.value) || 0) };
          if (l.nights.value !== '') o.nights = Math.floor(Number(l.nights.value));
          if (l.arrives.value !== '') o.check_in = l.arrives.value;
          if (v !== '') o[l.d.mode() === 'price' ? 'price' : 'discount'] = Number(v);
          return o;
        });
        const here = f.now.checked && !nowRow.hidden, gone = f.left.checked && !leftRow.hidden;
        if (q.rows.some((r) => r.ci && r.ci < t0) && !here && !gone) throw new Error('This stay began before today. Tick "The guest is here now" or "The guest has already left", or choose a later check-in day.');
        const base = { name: f.name.value, phone: f.phone.value, ci: q.rooms === 1 ? q.rows[0].ci : f.ci.value, co: q.rooms === 1 ? q.rows[0].co : f.co.value, source: f.source.value, checkInNow: here && (q.rooms > 1 || q.rows[0].ci <= t0), left: gone,
          paid: Number(f.paid.value || 0), method: f.method.value, guestId: picked ? picked.id : null, discountReason: f.dreason.value };
        let r;
        try {
          r = q.rooms === 1
            ? await A.manage.create(Object.assign(base, { type: rooms[0].type, room: f.room.value, discount: rooms[0].discount || 0, price: rooms[0].price }))
            : await A.manage.createGroup(Object.assign(base, { rooms }));
        } catch (x) {
          if (x.reason === 'sold_out' && q.rooms > 1) x.message += ' Nothing was booked.';
          throw x;
        }
        await A.refresh();
        const msg = q.rooms > 1 ? `Booked ${q.rooms} rooms for ${r.guest_name}, ${FD.naira(r.total)} in all.`
          : `Booked ${r.guest_name}, ${r.room_type}, reference ${r.ref}${r.discount_percent > 0 ? `, ${pct(r.discount_percent)}% off, ${FD.naira(r.total)} in all` : ''}.`;
        say(msg);
        openStay(r.booking_id, msg);                               // the stay opens right away: payments, discount, and the slip to print
      });
    } },
      kindPicker('room'),
      part('Guest',
        field('Returning guest?', f.find, 'Type part of their name or phone number and pick them: the form fills in.'),
        results, chip,
        h('div', { class: 'mgrid' }, field('Guest name', f.name), field('Phone number', f.phone, 'Used to find the guest again and to link Telegram later.'))),
      part('Stay', h('div', { class: 'mgrid three' }, field('Check-in', f.ci), field('Nights', f.nights), field('Check-out', f.co)),
        h('p', { class: 'mhint', text: 'Every room uses these dates unless you change a room below.' })),
      part('Rooms', box,
        h('div', { class: 'mact' }, h('button', { class: 'btn line small', type: 'button', text: '+ Add another room', onclick: () => { addLine().type.focus(); updatePrice(); } })),
        reasonField),
      part('Summary', price, avail.el),
      part('Payment', h('div', { class: 'mgrid' }, field('Amount paid so far (₦)', f.paid, 'One amount covers all the rooms.'), field('Payment method', f.method)),
        h('div', { class: 'mgrid' }, field('Source', f.source), roomField),
        nowRow, leftRow, lateNote),
      h('div', { class: 'mact' }, submit, h('button', { class: 'btn line', type: 'button', onclick: () => dlg.close(), text: 'Cancel' })), err);
    addLine();
    show('New booking', form);
    sync('ci');
    if (prefill && prefill.guest) pick(prefill.guest);
    (prefill && prefill.guest ? f.ci : f.find).focus();
  };


  /* ---------- other bookings: event hall, gym, pool ... (sql/025_services.sql; rules in service-core.js) ---------- */
  const V = window.AlejoSvc;
  const hasServices = () => !!(FD.services || []).length;
  // "What is being booked?" sits at the top of every New booking form; it appears only when the hotel has services
  const kindPicker = (current) => {
    if (!hasServices()) return null;
    const sel = select([['room', 'Room stay']].concat(FD.services.map((s) => ['svc:' + s.id, `${s.name} (${FD.naira(s.price)} ${V.unitOf(s.unit).per})`])), current);
    sel.setAttribute('aria-label', 'What is being booked');
    sel.addEventListener('change', () => openBooking(sel.value));
    return field('What is being booked?', sel);
  };
  const openBooking = (kind) => (kind && kind.startsWith('svc:') ? openNewService(kind.slice(4)) : openNew());
  const when = (b) => `${b.start === b.end ? FD.fmtDay(b.start) : FD.fmtDay(b.start) + ' to ' + FD.fmtDay(b.end)}${b.startTime ? ', ' + b.startTime + (b.endTime ? ' to ' + b.endTime : '') : ''}`;
  const payChip = (b) => (b.amount <= 0 ? ['', ''] : b.paid >= b.amount ? ['pos', 'Paid in full'] : b.paid > 0 ? ['part', 'Paid ' + FD.naira(b.paid)] : ['neg', 'Unpaid']);

  const openNewService = (svcId) => {
    const svc = (FD.services || []).find((s) => s.id === svcId);
    if (!svc) { openNew(); return; }
    const t0 = today(), U = V.unitOf(svc.unit);
    const f = {
      name: input({ type: 'text', required: true, maxlength: 80, autocomplete: 'off' }),
      phone: input({ type: 'tel', inputmode: 'tel', autocomplete: 'off', placeholder: '0803 000 0000' }),
      start: input({ type: 'date', required: true, min: t0, value: t0 }),
      end: input({ type: 'date', min: t0, value: t0 }),
      st: input({ type: 'time' }), et: input({ type: 'time' }),
      qty: input({ type: 'number', min: '1', step: '1', value: '1', inputmode: 'numeric' }),
      amount: input({ type: 'number', min: '0', step: 'any', inputmode: 'decimal' }),
      paid: input({ type: 'number', min: '0', step: 'any', placeholder: '0', inputmode: 'decimal' }),
      method: select(METHODS),
      source: select([['walk-in', 'Walk-in'], ['phone', 'Phone call'], ['booking.com', 'Booking.com'], ['online', 'Online or another platform'], ['other', 'Other']]),
      notes: input({ type: 'text', maxlength: 300, autocomplete: 'off', placeholder: 'Optional, for example the type of event' }),
    };
    let touched = false;                                              // once staff type their own amount, the price stops overwriting it
    f.amount.addEventListener('input', () => { touched = true; });
    const asksQty = V.asksQuantity(svc.unit);
    const qty = () => (asksQty ? Math.max(1, Math.floor(Number(f.qty.value) || 1)) : 1);
    const endDay = () => V.endFor(svc.unit, f.start.value, qty(), f.end.value);
    const hint = h('p', { class: 'mhint', 'aria-live': 'polite' });
    const err = h('p', { class: 'merr', role: 'alert' });
    const submit = h('button', { class: 'btn', type: 'submit', text: 'Create booking' });
    const sync = () => {
      if (V.asksEndDate(svc.unit)) { f.end.min = f.start.value || t0; if (f.end.value < f.start.value) f.end.value = f.start.value; }
      if (!touched) f.amount.value = String(V.amountFor(svc.price, qty()));
      const s = f.start.value, e = endDay();
      let text = '', hit = null;
      if (s && svc.exclusive) {
        hit = V.clashFor(FD.svcBookings, svc.id, s, e);
        text = hit ? `${svc.name} is already booked ${hit.start === hit.end ? 'on ' + FD.fmtDay(hit.start) : 'from ' + FD.fmtDay(hit.start) + ' to ' + FD.fmtDay(hit.end)} (${hit.name}). Choose another day.` : `${svc.name} is free on ${s === e ? FD.fmtDay(s) : FD.fmtDay(s) + ' to ' + FD.fmtDay(e)}.`;
      } else if (s && V.quantityMakesEnd(svc.unit)) text = `Runs from ${FD.fmtDay(s)} to ${FD.fmtDay(e)}.`;
      hint.textContent = text;
      hint.classList.toggle('clash', !!hit);                       // a taken day is shown in red, and the button waits for another day (the database still has the last word)
      submit.disabled = !!hit;
    };
    [f.start, f.end, f.qty].forEach((el) => el.addEventListener('input', sync));
    const form = h('form', { class: 'msec', onsubmit: (e) => {
      e.preventDefault();
      run(submit, err, async () => {
        const r = await A.manage.serviceCreate({ service: svc.id, name: f.name.value, phone: f.phone.value, start: f.start.value, end: endDay(), startTime: V.asksTimes(svc.unit) ? f.st.value : '', endTime: V.asksTimes(svc.unit) ? f.et.value : '',
          qty: qty(), amount: f.amount.value === '' ? null : Number(f.amount.value), paid: Number(f.paid.value || 0), method: f.method.value, source: f.source.value, notes: f.notes.value });
        dlg.close();
        say(`Booked ${r.customer} for ${r.service}, reference ${r.ref}.`);
        await A.refresh();
      });
    } },
      kindPicker('svc:' + svc.id),
      h('div', { class: 'mgrid' }, field('Customer name', f.name), field('Phone number', f.phone)),
      h('div', { class: 'mgrid' },
        field(V.asksEndDate(svc.unit) ? 'First day' : 'Date', f.start),
        V.asksEndDate(svc.unit) ? field('Last day', f.end, 'The same as the first day for one day.') : (asksQty ? field(U.ask, f.qty) : h('span'))),
      V.asksTimes(svc.unit) ? h('div', { class: 'mgrid' }, field('Starts at', f.st, 'Optional'), field('Ends at', f.et, 'Optional')) : null,
      hint,
      h('div', { class: 'mgrid' }, field(`Amount (₦), ${U.per} ${FD.naira(svc.price)}`, f.amount, 'Change it for a price you agreed with the customer.'), field('Paid so far (₦)', f.paid)),
      h('div', { class: 'mgrid' }, field('Payment method', f.method), field('Source', f.source)),
      field('Notes', f.notes),
      h('div', { class: 'mact' }, submit, h('button', { class: 'btn line', type: 'button', onclick: () => dlg.close(), text: 'Cancel' })), err);
    show('New booking', form);
    sync();
    f.name.focus();
  };

  // one service booking: details, payments, cancel
  const openSvc = (id, note) => {
    const b = (FD.svcBookings || []).find((x) => x.id === id);
    if (!b) { if (dlg.open) dlg.close(); return; }
    const err = h('p', { class: 'merr', role: 'alert' });
    const after = async (msg) => { await A.refresh(); say(msg); openSvc(id, msg); };
    const kv = h('dl', { class: 'mkv' }, [['Reference', b.ref], ['Service', b.service], ['Customer', b.name], b.phone ? ['Phone', b.phone] : null, ['When', when(b)], ['How many', V.countWord(b.unit, b.qty)],
      ['Amount', FD.naira(b.amount)], ['Paid', FD.naira(b.paid)], ['Still to pay', V.owed(b) > 0 ? FD.naira(V.owed(b)) : 'Nothing'], ['Booked via', b.src || 'not recorded'], b.notes ? ['Notes', b.notes] : null]
      .filter(Boolean).flatMap(([k, v]) => [h('dt', { text: k }), h('dd', { text: v })]));
    const amount = input({ type: 'number', step: 'any', inputmode: 'decimal', 'aria-label': 'Amount in naira', placeholder: 'Amount (₦)' });
    const pmethod = select(METHODS); pmethod.setAttribute('aria-label', 'Payment method');
    const pnote = input({ type: 'text', maxlength: 200, 'aria-label': 'Payment note', placeholder: 'Note (optional)' });
    const payList = (b.payments || []).map((p) => payRow(p, (e) => {
      if (!confirm(`Undo the ${p.amount < 0 ? 'refund' : 'payment'} of ${FD.naira(Math.abs(p.amount))}? It is removed from this booking and from Earnings. The activity log keeps your name.`)) return;
      run(e.currentTarget, err, async () => { await A.manage.undoServicePay(p.id); await after(`Undid ${FD.naira(Math.abs(p.amount))}.`); });
    }));
    const addPay = h('button', { class: 'btn line', type: 'button', text: 'Record payment' });
    addPay.addEventListener('click', () => run(addPay, err, async () => {
      const v = Number(amount.value);
      if (!v) throw new Error('Enter the amount received. Use a minus sign for a refund.');
      await A.manage.servicePay(b.id, v, pmethod.value, pnote.value);
      await after(v > 0 ? `Recorded ${FD.naira(v)}.` : `Recorded a refund of ${FD.naira(-v)}.`);
    }));
    const end = endings({ list: [b], thing: 'date', err, canCancel: () => true,
      cancel: async (reason, refund) => { await A.manage.serviceCancel(b.id, reason, refund); await done(`Booking ${b.ref} cancelled.`); },
      remove: async (reason) => { await A.manage.serviceRemove(b.id, reason); await done(`Booking ${b.ref} deleted.`); } });
    show(`${b.service}: ${b.name}`, note ? h('p', { class: 'mhint', role: 'status', text: note }) : null, kv,
      h('div', { class: 'msec' }, h('h3', { text: 'Payments' }), ...(payList.length ? payList : [h('p', { class: 'mhint', text: 'No payments recorded yet.' })]),
        h('div', { class: 'mgrid' }, amount, pmethod), pnote, h('div', { class: 'mact' }, addPay), h('p', { class: 'mhint', text: 'Use a minus sign for a refund.' })),
      end.buttons.length ? h('div', { class: 'mact' }, end.buttons) : null, ...end.boxes, err);
  };

  // the list under the stays: every booking of the hotel's other services
  const svcSec = $('#svcSec');
  const renderServices = () => {
    if (!svcSec) return;
    const any = hasServices() || (FD.svcBookings || []).length > 0;
    svcSec.hidden = !any;
    if (!any) return;
    const t = today(), mode = $('#svcFilter').value;
    let list = (FD.svcBookings || []).filter((b) => (mode === 'past' ? b.end < t : mode === 'all' ? true : b.end >= t));
    list = list.sort((a, b) => (mode === 'past' ? b.start.localeCompare(a.start) : a.start.localeCompare(b.start)));
    const ini = (n) => String(n || '?').split(/\s+/).filter(Boolean).map((p) => p[0].toUpperCase()).slice(0, 2).join('');
    $('#svcBody').replaceChildren(...(list.length ? list.map((b) => {
      const pc = payChip(b);
      return h('button', { class: 'tr cols-s', type: 'button', 'data-svc': b.id, onclick: () => openSvc(b.id) },
        h('div', { class: 'id' }, h('span', { class: 'disc', 'aria-hidden': 'true', style: `--h:${(b.name.length * 47) % 360}`, text: ini(b.name) }), h('div', {}, h('b', { text: b.name }), h('small', { text: b.ref + (b.phone ? ' · ' + b.phone : '') }))),
        h('div', {}, b.service, h('small', { class: 'sub', style: 'display:block;color:var(--muted);font-size:13px', text: V.countWord(b.unit, b.qty) })),
        h('div', {}, when(b)),
        h('div', { class: 'num' }, FD.naira(b.amount), pc[1] ? h('small', { class: 'paid ' + pc[0], text: pc[1] }) : null));
    }) : [h('p', { class: 'foot-note', text: mode === 'past' ? 'No past bookings.' : 'Nothing booked yet. Use New booking and choose a service.' })]));
  };

  /* ---------- one stay ---------- */
  const STATUS = { booked: 'Booked', checked_in: 'Checked in', checked_out: 'Checked out' };
  const openStay = (id, note) => {
    const b = FD.bookings.find((x) => x.id === id);
    if (!b) { if (dlg.open) dlg.close(); return; }
    const balance = money0(Math.max(0, b.total - (b.paid || 0)));
    const web = ST.website(b, FD.bookings), how = ST.paidWith(b);
    const rooms = ST.group(b, FD.bookings), many = rooms.length > 1, all = ST.money(rooms), cheaper = b.discount > 0 || b.agreedRate != null;
    const err = h('p', { class: 'merr', role: 'alert' });
    const after = async (msg) => { await A.refresh(); say(msg); openStay(id, msg); };

    const kv = h('dl', { class: 'mkv' },
      [['Reference', b.ref], ['Status', STATUS[b.status] || b.status], ['Room', `${b.type}${b.roomNo ? ', room ' + b.roomNo : ', room not assigned'}`],
        ['Stay', `${FD.fmtDay(b.in)} to ${FD.fmtDay(b.out)} (${plural(b.nights, 'night', 'nights')})`], ['Source', b.src],
        ...(cheaper ? [['Price a night', `${FD.naira(b.rate)} (list price ${FD.naira(b.listRate)}, ${pct(b.discount)}% off)`]] : []),
        ['Total', FD.naira(b.total) + (b.discount > 0 ? ` after ${pct(b.discount)}% off` : '')], ['Paid', FD.naira(b.paid || 0)],
        ['Balance', balance > 0 ? FD.naira(balance) : b.total > 0 ? 'None: paid in full' : 'None'], ['Booked by', b.bookedBy || (b.source === 'telegram' ? 'The Telegram bot' : web ? 'The hotel website' : 'Not recorded')]]
        .concat(web ? [['Chose on website', web.name], ['Website reference', web.ref]] : [], how ? [['Paid by', how]] : [])
        .concat(b.rating ? [['Guest rating', b.rating + ' out of 5']] : [])
        .flatMap(([k, v]) => [h('dt', { text: k }), h('dd', { text: v })]));

    // check-out day: make the stay longer or shorter (sql/058). The price follows the nights; payments stay as they are.
    const canMove = b.status === 'booked' || b.status === 'checked_in';
    const outDay = input({ type: 'date', value: b.out, min: addDays(b.status === 'checked_in' ? (b.in > today() ? b.in : today()) : b.in, b.status === 'checked_in' && b.in <= today() ? 0 : 1), max: addDays(b.in, 90), 'aria-label': 'New check-out day', disabled: !canMove });
    const outHint = h('p', { class: 'mhint' });
    const rateNow = b.nights ? money0(b.total / b.nights) : 0;
    // a booking of several rooms: one tick moves every room that is still booked or in house to the same day
    const live = rooms.filter((x) => x.status === 'booked' || x.status === 'checked_in');
    const allBox = live.length > 1 ? h('input', { type: 'checkbox', checked: true }) : null;
    const allRow = allBox ? h('label', { class: 'mcheck' }, allBox, h('span', { text: `Change all ${live.length} rooms of this booking to this day` })) : null;
    const set = () => (allBox && allBox.checked ? live : [b]);
    const sums = (day) => set().reduce((s, x) => { const n = nightsTo(x.in, day), r = x.nights ? x.total / x.nights : 0; return { was: s.was + x.total, now: s.now + r * n, nights: s.nights + n - x.nights }; }, { was: 0, now: 0, nights: 0 });
    const outSums = () => {
      const n = nightsTo(b.in, outDay.value);
      if (!outDay.value || n < 1 || (outDay.value === b.out && !(allBox && allBox.checked && live.some((x) => x.out !== b.out)))) { outHint.textContent = ''; return; }
      const s = sums(outDay.value), many2 = set().length > 1;
      outHint.textContent = (many2 ? `${plural(set().length, 'room', 'rooms')}: ${s.nights > 0 ? plural(s.nights, 'night', 'nights') + ' more' : s.nights < 0 ? plural(-s.nights, 'night', 'nights') + ' fewer' : 'same nights'} in all. ` : `${plural(n, 'night', 'nights')} in all. `) +
        `The ${many2 ? 'rooms come' : 'stay comes'} to ${FD.naira(Math.round(s.now))} (was ${FD.naira(s.was)}).`;
    };
    outDay.addEventListener('input', outSums);
    if (allBox) allBox.addEventListener('change', outSums);
    const saveOut = h('button', { class: 'btn line', type: 'button', text: 'Save check-out day', disabled: !canMove });
    saveOut.addEventListener('click', () => run(saveOut, err, async () => {
      const every = !!(allBox && allBox.checked);
      if (!outDay.value || (outDay.value === b.out && !(every && live.some((x) => x.out !== b.out)))) { err.textContent = 'Choose a different check-out day.'; return; }
      const s = sums(outDay.value), k = set().length;
      if (!confirm(k > 1 ? `Move the check-out of all ${k} rooms of ${b.guest} to ${FD.fmtDay(outDay.value)}?\n\nThe rooms come to ${FD.naira(Math.round(s.now))} (was ${FD.naira(s.was)}). Payments stay as they are. If any room cannot move, none do.`
        : `Move ${b.guest}'s check-out from ${FD.fmtDay(b.out)} to ${FD.fmtDay(outDay.value)}?\n\nThe stay comes to ${FD.naira(Math.round(s.now))} (was ${FD.naira(s.was)}). Payments stay as they are.`)) return;
      await A.manage.checkout(b.id, outDay.value, every);
      await after(k > 1 ? `Check-out of ${k} rooms moved to ${FD.fmtDay(outDay.value)}.` : `Check-out moved to ${FD.fmtDay(outDay.value)}.`);
    }));

    // room number
    const room = input({ type: 'text', maxlength: 20, autocomplete: 'off', value: b.roomNo, 'aria-label': 'Room number', placeholder: 'Room number' });
    const saveRoom = h('button', { class: 'btn line', type: 'button', text: 'Save room', disabled: b.status === 'checked_out' });
    saveRoom.addEventListener('click', () => run(saveRoom, err, async () => { await A.manage.room(b.id, room.value); await after(room.value.trim() ? `Room ${room.value.trim()} saved.` : 'Room number cleared.'); }));

    // payments
    const amount = input({ type: 'number', step: 'any', inputmode: 'decimal', 'aria-label': 'Amount in naira', placeholder: 'Amount (₦)' });
    const method = select(METHODS, web && !web.confirmed ? web.method : undefined);   // ready for what they chose on the website; the amount is still typed
    method.setAttribute('aria-label', 'Payment method');
    const pnote = input({ type: 'text', maxlength: 200, 'aria-label': 'Payment note', placeholder: 'Note (optional)' });
    const left = (v) => (v > 0 ? FD.naira(v) + ' to pay' : 'nothing left to pay');
    const payFor = many ? select([['all', `All ${rooms.length} rooms (${left(all.balance)})`], ['one', `This room only (${left(balance)})`]]) : null;
    if (payFor) payFor.setAttribute('aria-label', 'What this money pays for');
    const addPay = h('button', { class: 'btn line', type: 'button', text: 'Record payment' });
    addPay.addEventListener('click', () => run(addPay, err, async () => {
      const v = Number(amount.value);
      if (!v) throw new Error('Enter the amount received. Use a minus sign for a refund.');
      const whole = !!payFor && payFor.value === 'all';
      await (whole ? A.manage.payGroup : A.manage.pay)(b.id, v, method.value, pnote.value);
      await after((v > 0 ? `Recorded ${FD.naira(v)}` : `Recorded a refund of ${FD.naira(-v)}`) + (whole ? ` for all ${rooms.length} rooms.` : '.'));
    }));
    const payList = (b.payments || []).map((p) => payRow(p, (e) => {
      const shared = p.batch ? rooms.flatMap((x) => x.payments || []).filter((x) => x.batch === p.batch) : [p];
      const whole = Math.abs(money0(shared.reduce((s, x) => s + x.amount, 0)));
      if (!confirm(`Undo the ${p.amount < 0 ? 'refund' : 'payment'} of ${FD.naira(whole)}?${shared.length > 1 ? ` It was one payment over ${shared.length} rooms, so all of it is undone.` : ''} It is removed from the stay and from Earnings. The activity log keeps your name.`)) return;
      run(e.currentTarget, err, async () => { await A.manage.undoPay(p.id); await after(`Undid ${FD.naira(whole)}.`); });
    }));

    // a discount: type the agreed price or the rate, Alejo does the sums (booked or in-house stays only)
    let discountBox = null;
    if (b.status === 'booked' || b.status === 'checked_in') {
      const dwhy = input({ type: 'text', maxlength: 200, autocomplete: 'off', value: b.discountReason || '', placeholder: 'Reason (optional)', 'aria-label': 'Reason for the discount' });
      const dprice = h('p', { class: 'mprice', 'aria-live': 'polite' });
      const pair = discountPair(() => b.listRate, () => showCalc(), b.agreedRate != null ? 'price' : 'percent', b.agreedRate != null ? b.agreedRate : b.discount ? pct(b.discount) : '');
      const showCalc = () => {
        const d = ST.discounted(b.listRate, pair.mode(), pair.value()), total = money0(d.rate * b.nights), paid = b.paid || 0;
        if (!b.listRate || !b.nights) { dprice.textContent = ''; return; }
        if (!d.ok) { dprice.textContent = `The price must be from 0 to ${FD.naira(b.listRate)} a night.`; return; }
        let t = `${plural(b.nights, 'night', 'nights')} × ${FD.naira(d.rate)} = ${FD.naira(total)}.`;
        if (d.rate < b.listRate) t += ` ${pct(d.percent)}% off ${FD.naira(b.listRate)} a night, ${FD.naira(money0(b.listRate * b.nights - total))} less.`;
        if (paid > 0) t += paid > total ? ` They are paying ${FD.naira(money0(paid - total))} more than the total.` : paid === total ? ' Paid in full.' : ` Balance ${FD.naira(money0(total - paid))}.`;
        dprice.textContent = t;
      };
      showCalc();
      const apply = h('button', { class: 'btn line', type: 'button', text: cheaper ? 'Update discount' : 'Apply discount' });
      apply.addEventListener('click', () => run(apply, err, async () => {
        const v = pair.value(), byPrice = pair.mode() === 'price' && v !== '';
        const r = await A.manage.discount(b.id, byPrice ? 0 : Number(v) || 0, dwhy.value, byPrice ? Number(v) : null);
        await after(Number(r.net_rate) < b.listRate ? `${FD.naira(Number(r.net_rate))} a night (${pct(r.discount_percent)}% off) applied.` : 'Discount removed.');
      }));
      discountBox = h('div', { class: 'msec' }, h('h3', { text: many ? 'Discount (this room)' : 'Discount' }),
        cheaper ? h('p', { class: 'mhint', text: `${pct(b.discount)}% off, given by ${b.discountBy || 'staff'}${b.discountReason ? ': ' + b.discountReason : ''}.` }) : null,
        h('div', { class: 'mgrid three' }, field('Agreed price a night (₦)', pair.price), field('Discount (%)', pair.percent), field('Reason', dwhy)), dprice, h('div', { class: 'mact' }, apply));
    }

    // the other rooms on the same booking, and what the whole of it comes to
    const together = many ? h('div', { class: 'msec' }, h('h3', { text: `Booked together: ${rooms.length} rooms` }),
      h('p', { class: 'mprice', text: `All rooms: ${FD.naira(all.total)}. Paid ${FD.naira(all.paid)}. ${all.balance > 0 ? 'Balance ' + FD.naira(all.balance) + '.' : 'Paid in full.'}` }),
      rooms.slice(1).map((x) => h('button', { class: 'mresult', type: 'button', onclick: () => openStay(x.id) },
        h('b', { text: `${x.type}${x.roomNo ? ', room ' + x.roomNo : ''}` }),
        h('small', { text: `${STATUS[x.status] || x.status} · ${x.in === b.in && x.out === b.out ? '' : `${FD.fmtDay(x.in)} to ${FD.fmtDay(x.out)}, ${plural(x.nights, 'night', 'nights')} · `}${FD.naira(x.total)} · paid ${FD.naira(x.paid || 0)} · reference ${x.ref}` })))) : null;

    // check in / out and cancel
    const actions = [];
    if (b.status === 'booked') {
      const early = b.in > today();
      const inBtn = h('button', { class: 'btn', type: 'button', text: early ? 'Check in early' : 'Check in' });
      inBtn.addEventListener('click', () => {
        if (early && !confirm(earlyAsk(b))) return;
        run(inBtn, err, async () => { const r = await A.manage.status(b.id, 'checkin'); await after(checkedIn(b, r)); });
      });
      actions.push(inBtn);
    }
    if (b.status === 'checked_in') {
      const outBtn = h('button', { class: 'btn', type: 'button', text: 'Check out' });
      outBtn.addEventListener('click', () => run(outBtn, err, async () => {
        const ask = checkoutAsk(b);
        if (ask && !confirm(ask)) return;
        const r = await A.manage.status(b.id, 'checkout'); await after(checkedOut(b, r));
      }));
      actions.push(outBtn);
    }
    const end = endings({ list: rooms, thing: 'room', err, canCancel: (x) => x.status === 'booked',
      cancel: async (reason, refund, all) => { const r = await A.manage.cancel(b.id, reason, refund, all); await done(r && r.rooms > 1 ? `${r.rooms} rooms cancelled.` : `Booking ${b.ref} cancelled.`); },
      remove: async (reason, all) => { const r = await A.manage.remove(b.id, all, reason); await done(r && r.rooms > 1 ? `${r.rooms} rooms deleted.` : `Booking ${b.ref} deleted.`); } });
    actions.push(h('button', { class: 'btn line', type: 'button', text: 'Print slip', onclick: () => openSlip(b) }));

    show(b.guest,
      note ? h('p', { class: 'mhint', role: 'status', text: note }) : null,
      kv,
      actions.length ? h('div', { class: 'mact' }, actions) : null,
      end.buttons.length ? h('div', { class: 'mact' }, end.buttons) : null, ...end.boxes,
      h('div', { class: 'msec' }, h('h3', { text: 'Check-out day' }), canMove ? null : h('p', { class: 'mhint', text: 'This stay is finished, so its dates cannot change.' }),
        h('div', { class: 'mact' }, outDay, saveOut), allRow, outHint),
      together,
      discountBox,
      h('div', { class: 'msec' }, h('h3', { text: 'Room number' }), h('div', { class: 'mact' }, room, saveRoom)),
      h('div', { class: 'msec' }, h('h3', { text: 'Payments' }),
        web && web.text ? h('p', { class: 'sd-note ' + (web.confirmed ? 'info' : 'warn') }, web.text,
          web.proof && !web.confirmed ? h('a', { href: web.proof, target: '_blank', rel: 'noopener noreferrer', text: ' Open the receipt (' + web.proof.split('/')[2] + ')' }) : null) : null,
        ...(payList.length ? payList : [h('p', { class: 'mhint', text: 'No payments recorded yet.' })]),
        h('div', { class: 'mgrid' }, amount, method), payFor, pnote, h('div', { class: 'mact' }, addPay), h('p', { class: 'mhint', text: 'Use a minus sign for a refund. Recorded by mistake? Press Undo beside it.' })),
      err);
  };

  /* ---------- the guest slip: 80 mm (or 58 mm) receipt paper, with a signature place for check-in and for check-out ---------- */
  const slipNode = (b) => {
    const facts = window.FD_FACTS || {}, hotel = (A.hotel && A.hotel()) || {}, me = (A.me && (A.me.name || A.me.email)) || '';
    const row = (k, v, cls) => h('div', { class: 'slip-row ' + (cls || '') }, h('span', { text: k }), h('span', { text: v }));
    const rule = () => h('hr', { class: 'slip-rule' });
    const rooms = ST.group(b, FD.bookings), many = rooms.length > 1, all = ST.money(rooms), owed = all.balance;
    const shared = ST.slipShared(rooms), lines = ST.slipLines(rooms);
    const sign = (label) => h('div', { class: 'slip-sign' }, h('b', { text: label }), h('div', { class: 'slip-line', text: 'Guest signature' }),
      h('div', { class: 'slip-meta' }, h('span', { text: 'Date and time:' }), h('span', { class: 'slip-fill' })), h('div', { class: 'slip-meta' }, h('span', { text: 'Staff:' }), h('span', { class: 'slip-fill' })));
    return h('div', { class: 'slip' },
      h('div', { class: 'slip-head' }, h('b', { text: facts.HOTEL_NAME || hotel.name || 'Hotel' }),
        facts.HOTEL_ADDRESS ? h('span', { text: facts.HOTEL_ADDRESS }) : null, facts.HOTEL_PHONE ? h('span', { text: 'Tel ' + facts.HOTEL_PHONE }) : null),
      rule(), row('GUEST SLIP', 'Ref ' + b.ref, 'strong'), rule(),
      row('Guest', b.guest), b.phone ? row('Phone', b.phone) : null,
      row(many ? 'Rooms' : 'Room', many ? String(rooms.length) : `${b.type}${b.roomNo ? ' ' + b.roomNo : ''}`),
      // one set of dates at the top when every room has them; otherwise each line below carries its own
      shared ? [row('Check-in', FD.fmtDay(shared.in) + ' ' + shared.in.slice(0, 4)), row('Check-out', FD.fmtDay(shared.out) + ' ' + shared.out.slice(0, 4)), row('Nights', String(shared.nights))] : null, rule(),
      lines.map((g) => [
        many ? row(`${g.qty > 1 ? g.qty + ' × ' : ''}${g.type}${g.roomNo ? ' ' + g.roomNo : ''}`, FD.naira(g.gross)) : null,
        many ? h('div', { class: 'slip-sub', text: `${plural(g.nights, 'night', 'nights')} × ${FD.naira(g.listRate)}${g.qty > 1 ? ` × ${g.qty} rooms` : ''}${shared ? '' : `, ${FD.fmtDay(g.in)} to ${FD.fmtDay(g.out)}`}` })
          : row(`${plural(g.nights, 'night', 'nights')} × ${FD.naira(g.listRate)}`, FD.naira(g.gross)),
        many ? h('div', { class: 'slip-sub', text: `${g.refs.length > 1 ? 'Refs' : 'Ref'} ${g.refs.join(', ')}` }) : null,
        g.total < g.gross ? row(`Discount ${pct(g.discount)}%`, '−' + FD.naira(money0(g.gross - g.total))) : null]),
      row('TOTAL', FD.naira(all.total), 'strong'), row('Paid', FD.naira(all.paid)),
      row(owed > 0 ? 'BALANCE' : 'PAID IN FULL', owed > 0 ? FD.naira(owed) : '✓', 'strong'), rule(),
      row('ID checked', '[  ] Yes   Type: ______'), rule(),
      sign('CHECK-IN'), rule(), sign('CHECK-OUT'), rule(),
      h('div', { class: 'slip-foot' }, facts.CHECKIN_TIME ? h('span', { text: 'Check-in from ' + facts.CHECKIN_TIME }) : null, facts.CHECKOUT_TIME ? h('span', { text: 'Checkout by ' + facts.CHECKOUT_TIME }) : null,
        b.bookedBy ? h('span', { text: 'Booked by ' + b.bookedBy }) : null,
        h('span', { text: `Printed ${new Date().toLocaleString('en-GB', { day: 'numeric', month: 'short', year: 'numeric', hour: '2-digit', minute: '2-digit', timeZone: hotel.timezone || 'Africa/Lagos' })}${me ? ' by ' + me : ''}` }),
        h('span', { text: 'Thank you for staying with us.' })));
  };
  const openSlip = (b) => {
    let width = '80';
    try { width = localStorage.getItem('alejo_slip_width') || '80'; } catch (e) { /* private mode */ }
    const wsel = select([['80', 'Paper 80 mm (usual receipt roll)'], ['58', 'Paper 58 mm (narrow roll)']]); wsel.value = width; wsel.setAttribute('aria-label', 'Paper width');
    const holder = h('div', { class: 'slip-preview slip-w' + width }, slipNode(b));
    wsel.addEventListener('change', () => { width = wsel.value; holder.className = 'slip-preview slip-w' + width; try { localStorage.setItem('alejo_slip_width', width); } catch (e) { /* private mode */ } });
    const printIt = h('button', { class: 'btn', type: 'button', text: 'Print slip' });
    printIt.addEventListener('click', () => {
      // print only the slip: a copy is put at the end of the page for the print, and the paper size is set for the chosen width
      const old = document.getElementById('slipPrint'); if (old) old.remove();
      const page = document.getElementById('slipPage') || document.head.appendChild(h('style', { id: 'slipPage' }));
      page.textContent = `@page { size: ${width}mm auto; margin: 2mm; }`;
      const copy = h('div', { id: 'slipPrint', class: 'slip-w' + width }, slipNode(b));
      document.body.append(copy);
      const done = () => { copy.remove(); window.removeEventListener('afterprint', done); };
      window.addEventListener('afterprint', done);
      window.print();
    });
    show('Guest slip', h('p', { class: 'mhint', text: 'A small slip for the guest: their stay and what they owe, with a place to sign when they arrive and when they leave.' }),
      h('div', { class: 'mgrid' }, field('Paper', wsel), h('span')), holder,
      h('div', { class: 'mact' }, printIt, h('button', { class: 'btn line', type: 'button', text: 'Back to the stay', onclick: () => openStay(b.id) })));
  };

  /* ---------- cancelled bookings: still deletable, with any money kept from them ---------- */
  let showAllCancelled = false;
  const renderCancelled = () => {
    const list = FD.cancelled || [], sec = $('#cancelSec');
    if (!sec) return;
    sec.hidden = !A.can('manager') || !list.length;
    if (sec.hidden) return;
    const rows = (showAllCancelled ? list : list.slice(0, 8)).map((c) => {
      const del = h('button', { class: 'btn line small', type: 'button', text: 'Delete', 'aria-label': `Delete the cancelled booking of ${c.guest}, ${c.ref}` });
      del.addEventListener('click', async () => {
        if (!confirm(`Delete the cancelled booking of ${c.guest}?${c.paid ? ` The ${FD.naira(c.paid)} kept from it comes off Earnings.` : ''} You cannot undo this from the dashboard.`)) return;
        busy(del, true);
        try { await (c.kind === 'service' ? A.manage.serviceRemove(c.id) : A.manage.remove(c.id, false)); say(`Booking ${c.ref} deleted.`); await A.refresh(); } catch (e) { say(e.message); busy(del, false); }
      });
      return h('div', { class: 'brow' }, h('div', {}, h('b', { text: `${c.guest}: ${c.what}` }),
        h('small', { text: [`${FD.fmtDay(c.from)}${c.to !== c.from ? ' to ' + FD.fmtDay(c.to) : ''}`, 'ref ' + c.ref, `cancelled ${stamp(c.at)}${c.by ? ' by ' + c.by : ''}`, c.reason, c.paid ? FD.naira(c.paid) + ' kept' : 'no money kept'].filter(Boolean).join(' · ') })), del);
    });
    if (!showAllCancelled && list.length > 8) rows.push(h('div', { class: 'brow' }, link(`Show all ${list.length}`, () => { showAllCancelled = true; renderCancelled(); })));
    $('#clist').replaceChildren(...rows);
  };

  /* ---------- blocked rooms ---------- */
  const renderBlocks = () => {
    const t0 = today();
    const list = (FD.blocks || []).filter((k) => k.end > t0);
    $('#blist').replaceChildren(...(list.length ? list.map((k) => {
      const rm = h('button', { class: 'btn line small', type: 'button', text: 'Remove', 'aria-label': `Remove the block of ${plural(k.rooms, 'room', 'rooms')} (${k.type})` });
      rm.addEventListener('click', async () => {
        if (!confirm('Put these rooms back on sale?')) return;
        busy(rm, true);
        try { await A.manage.unblock(k.id); say('Rooms are back on sale.'); await A.refresh(); } catch (e) { say(e.message); busy(rm, false); }
      });
      return h('div', { class: 'brow' }, h('div', {}, h('b', { text: `${k.type}: ${plural(k.rooms, 'room', 'rooms')}` }),
        h('small', { text: `${FD.fmtDay(k.start)} to ${FD.fmtDay(k.end)}${k.reason ? ', ' + k.reason : ''}` })), rm);
    }) : [h('p', { class: 'foot-note', text: 'No rooms are blocked.' })]));
  };
  const openBlock = () => {
    const t0 = today();
    const f = { type: select(FD.roomTypes.map((r) => [r.name, `${r.name} (${plural(r.total, 'room', 'rooms')})`])), rooms: input({ type: 'number', min: '1', value: '1', required: true, inputmode: 'numeric' }),
      start: input({ type: 'date', required: true, min: t0, value: t0 }), end: input({ type: 'date', required: true, min: addDays(t0, 1), value: addDays(t0, 1) }),
      reason: input({ type: 'text', maxlength: 200, autocomplete: 'off', placeholder: 'For example repainting, or booked on Booking.com' }) };
    const avail = availabilityHint(() => [f.start.value, f.end.value]);
    const err = h('p', { class: 'merr', role: 'alert' });
    const submit = h('button', { class: 'btn', type: 'submit', text: 'Block rooms' });
    const sync = () => { if (f.end.value <= f.start.value) f.end.value = addDays(f.start.value, 1); f.end.min = addDays(f.start.value, 1); avail.update(); };
    f.start.addEventListener('change', sync); f.end.addEventListener('change', sync);
    show('Block rooms', h('form', { class: 'msec', onsubmit: (e) => {
      e.preventDefault();
      run(submit, err, async () => {
        await A.manage.block({ type: f.type.value, rooms: Number(f.rooms.value), start: f.start.value, end: f.end.value, reason: f.reason.value });
        dlg.close(); say('Rooms blocked.'); await A.refresh();
      });
    } },
    h('p', { class: 'mhint', text: 'Blocked rooms cannot be booked by anyone: the desk, the Telegram bot or the phone line. The night of the end date is not blocked, like a check-out day.' }),
    h('div', { class: 'mgrid' }, field('Room type', f.type), field('Number of rooms', f.rooms), field('From', f.start), field('Until (check-out day)', f.end)),
    field('Reason', f.reason), avail.el, h('div', { class: 'mact' }, submit, h('button', { class: 'btn line', type: 'button', onclick: () => dlg.close(), text: 'Cancel' })), err));
    avail.update();
  };

  /* ---------- wiring ---------- */
  $('#bnew').hidden = false;
  $('#blocksSec').hidden = !A.can('manager');                           // blocking rooms is a manager's call
  $('#bnew').addEventListener('click', () => openNew());
  $('#bblock').addEventListener('click', openBlock);
  // the stay panel (drawn by app.js) has three real buttons: check in, check out, and the full stay dialog (room, payments, cancel)
  $('#bdetail').addEventListener('click', async (e) => {
    const btn = e.target.closest('[data-act]');
    if (!btn || btn.disabled) return;
    const b = FD.bookings.find((x) => x.id === btn.dataset.sid);
    if (!b) return;
    if (btn.dataset.sids) { bulkStatus(btn, b); return; }
    if (btn.dataset.act === 'manage') { openStay(b.id); return; }
    if (btn.dataset.act === 'slip') { openSlip(b); return; }
    const out = btn.dataset.act === 'checkout';
    if (!out && btn.dataset.early && !confirm(earlyAsk(b))) return;
    const ask = out ? checkoutAsk(b) : null;
    if (ask && !confirm(ask)) return;
    busy(btn, true);
    try { const r = await A.manage.status(b.id, out ? 'checkout' : 'checkin'); say(out ? checkedOut(b, r) : checkedIn(b, r)); await A.refresh(); }
    catch (err) { say(err.message || 'That did not work.'); busy(btn, false); }
  });
  // "Book again" on the Guests page opens New booking with that guest filled in (bookings.html?book=GUEST_ID)
  const bookId = new URLSearchParams(location.search).get('book');
  if (bookId) {
    try { history.replaceState(null, '', location.pathname); } catch (e) { /* ignore */ }
    A.guests.profile(bookId).then((r) => { if (r && r.ok) openNew({ guest: { id: r.guest.id, name: r.guest.name, phone: r.guest.phone, notes: r.guest.notes, usual_discount: r.guest.usual_discount,
      stays: r.totals.stays, last_room_type: (r.stays[0] || {}).room_type } }); }).catch(() => {});
  }
  if ($('#svcFilter')) $('#svcFilter').addEventListener('change', renderServices);
  window.addEventListener('alejo:data', () => { renderBlocks(); renderServices(); renderCancelled(); });
  renderCancelled();
  renderBlocks();
  renderServices();
})();
