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
  // an early arrival: checking in makes the stay start today (sql/034), with the extra nights at the price the booking was sold at
  const nightsTo = (from, to) => Math.round((Date.parse(to + 'T00:00:00Z') - Date.parse(from + 'T00:00:00Z')) / 86400000);
  const earlyAsk = (b) => {
    const extra = nightsTo(today(), b.in), rate = b.nights ? Math.round(b.total / b.nights) : 0;
    return `${b.guest} is booked from ${FD.fmtDay(b.in)}. Check them in today?\n\nThe stay will start today: ${extra} more night${extra === 1 ? '' : 's'}` +
      (rate ? ` at ${FD.naira(rate)} (${FD.naira(rate * extra)} more)` : '') + '.';
  };
  // an early departure: checking out makes the stay end today (sql/035), so the nights not used are not charged; payments stay as they are
  const checkoutAsk = (b) => {
    const rate = b.nights ? Math.round(b.total / b.nights) : 0, paid = b.paid || 0;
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
  const run = async (btn, errEl, fn) => {
    errEl.textContent = ''; busy(btn, true);
    try { await fn(); } catch (e) { errEl.textContent = e.message || 'That did not work.'; } finally { busy(btn, false); }
  };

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
    const t0 = today();
    let picked = null;                                              // a returning guest chosen from the search (sql/037)
    const f = {
      find: input({ type: 'search', autocomplete: 'off', placeholder: 'Type a name or phone number', 'aria-label': 'Find a returning guest' }),
      name: input({ type: 'text', required: true, maxlength: 80, autocomplete: 'off' }),
      phone: input({ type: 'tel', inputmode: 'tel', autocomplete: 'off', placeholder: '0803 000 0000' }),
      type: select(FD.roomTypes.map((r) => [r.name, `${r.name} (${FD.naira(r.rate)} a night)`])),
      ci: input({ type: 'date', required: true, min: t0, value: t0 }),
      co: input({ type: 'date', required: true, min: t0, value: addDays(t0, 1) }),
      source: select([['walk-in', 'Walk-in'], ['phone', 'Phone call'], ['booking.com', 'Booking.com'], ['online', 'Online or another platform'], ['other', 'Other']]),
      room: input({ type: 'text', maxlength: 20, autocomplete: 'off', placeholder: 'Optional, for example 204' }),
      now: h('input', { type: 'checkbox' }),
      paid: input({ type: 'number', min: '0', step: '100', placeholder: '0', inputmode: 'numeric' }),
      method: select(METHODS),
      discount: input({ type: 'number', min: '0', max: '100', step: '0.5', inputmode: 'decimal', placeholder: '0', 'aria-label': 'Discount in percent' }),
      dreason: input({ type: 'text', maxlength: 200, autocomplete: 'off', placeholder: 'Optional, for example regular guest' }),
    };
    const nowRow = h('label', { class: 'mcheck' }, f.now, 'The guest is here now: check them in');
    const avail = availabilityHint(() => [f.ci.value, f.co.value]);
    const price = h('p', { class: 'mprice', 'aria-live': 'polite' });
    const results = h('div', { class: 'mresults' });
    const chip = h('p', { class: 'mchip', hidden: true });
    const reasonField = field('Reason for the discount', f.dreason);
    const err = h('p', { class: 'merr', role: 'alert' });
    const submit = h('button', { class: 'btn', type: 'submit', text: 'Create booking' });
    const updatePrice = () => {
      const t = FD.roomTypes.find((r) => r.name === f.type.value), n = f.ci.value && f.co.value && f.co.value > f.ci.value ? nightsTo(f.ci.value, f.co.value) : 0;
      price.textContent = priceText(t ? t.rate : 0, n, f.discount.value, Number(f.paid.value) || 0);
      reasonField.hidden = !(Number(f.discount.value) > 0);
    };
    const sync = () => {
      if (f.co.value && f.ci.value && f.co.value <= f.ci.value) f.co.value = addDays(f.ci.value, 1);
      f.co.min = f.ci.value ? addDays(f.ci.value, 1) : t0;
      nowRow.hidden = f.ci.value !== t0;
      if (nowRow.hidden) f.now.checked = false;
      avail.update(); updatePrice();
    };
    f.ci.addEventListener('change', sync); f.co.addEventListener('change', sync);
    [f.type, f.discount, f.paid].forEach((el) => el.addEventListener('input', updatePrice));
    f.type.addEventListener('change', updatePrice);

    const clearPick = () => { picked = null; chip.hidden = true; };
    const pick = (g) => {
      picked = g; f.name.value = g.name; f.phone.value = g.phone ? String(g.phone).replace(/^\+234/, '0') : '';
      if (g.last_room_type && FD.roomTypes.some((r) => r.name === g.last_room_type)) f.type.value = g.last_room_type;
      f.discount.value = Number(g.usual_discount) > 0 ? pct(g.usual_discount) : '';
      chip.hidden = false;
      chip.replaceChildren(`Booking for ${g.name}, a returning guest${g.stays ? ` (${plural(g.stays, 'stay', 'stays')})` : ''}.${g.notes ? ' Note: ' + g.notes + '.' : ''} `,
        h('button', { class: 'web-link', type: 'button', text: 'Not them', onclick: clearPick }));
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
        const r = await A.manage.create({ name: f.name.value, phone: f.phone.value, type: f.type.value, ci: f.ci.value, co: f.co.value, source: f.source.value,
          room: f.room.value, checkInNow: f.now.checked && !nowRow.hidden, paid: Number(f.paid.value || 0), method: f.method.value,
          guestId: picked ? picked.id : null, discount: Number(f.discount.value) || 0, discountReason: f.dreason.value });
        await A.refresh();
        const msg = `Booked ${r.guest_name}, ${r.room_type}, reference ${r.ref}${r.discount_percent > 0 ? `, ${pct(r.discount_percent)}% off, ${FD.naira(r.total)} in all` : ''}.`;
        say(msg);
        openStay(r.booking_id, msg);                               // the stay opens right away: payments, discount, and the slip to print
      });
    } },
      kindPicker('room'),
      field('Returning guest?', f.find, 'Type part of their name or phone number and pick them: the form fills in.'),
      results, chip,
      h('div', { class: 'mgrid' },
        field('Guest name', f.name), field('Phone number', f.phone, 'Used to find the guest again and to link Telegram later.'),
        field('Room type', f.type), field('Source', f.source),
        field('Check-in', f.ci), field('Check-out', f.co),
        field('Room number', f.room), field('Discount (%)', f.discount, 'Optional. Alejo works out the price.')),
      reasonField,
      price,
      h('div', { class: 'mgrid' }, field('Amount paid so far (₦)', f.paid), field('Payment method', f.method)),
      avail.el, nowRow,
      h('div', { class: 'mact' }, submit, h('button', { class: 'btn line', type: 'button', onclick: () => dlg.close(), text: 'Cancel' })), err);
    show('New booking', form);
    avail.update(); updatePrice();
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
      amount: input({ type: 'number', min: '0', step: '100', inputmode: 'numeric' }),
      paid: input({ type: 'number', min: '0', step: '100', placeholder: '0', inputmode: 'numeric' }),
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
    const amount = input({ type: 'number', step: '100', inputmode: 'numeric', 'aria-label': 'Amount in naira', placeholder: 'Amount (₦)' });
    const pmethod = select(METHODS); pmethod.setAttribute('aria-label', 'Payment method');
    const pnote = input({ type: 'text', maxlength: 200, 'aria-label': 'Payment note', placeholder: 'Note (optional)' });
    const payTz = (window.Alejo && window.Alejo.hotel && window.Alejo.hotel() && window.Alejo.hotel().timezone) || 'Africa/Lagos';
    const payList = (b.payments || []).map((p) => h('div', { class: 'mpay' },
      h('span', {}, `${p.amount < 0 ? 'Refund ' : ''}${FD.naira(Math.abs(p.amount))}`, h('small', { text: [window.AlejoStay.methodName(p.method), p.note].filter(Boolean).map((x) => ' ' + x).join(' ·') })),
      h('small', { text: new Date(p.at).toLocaleString('en-GB', { timeZone: payTz, day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' }) })));
    const addPay = h('button', { class: 'btn line', type: 'button', text: 'Record payment' });
    addPay.addEventListener('click', () => run(addPay, err, async () => {
      const v = Number(amount.value);
      if (!v) throw new Error('Enter the amount received. Use a minus sign for a refund.');
      await A.manage.servicePay(b.id, v, pmethod.value, pnote.value);
      await after(v > 0 ? `Recorded ${FD.naira(v)}.` : `Recorded a refund of ${FD.naira(-v)}.`);
    }));
    let cancelBox = null, showCancel = null;
    if (A.can('manager')) {                                          // cancelling is a manager's call (the database enforces it too)
      const reason = input({ type: 'text', maxlength: 200, 'aria-label': 'Reason for cancelling', placeholder: 'Reason (optional)' });
      const confirmBtn = h('button', { class: 'btn danger', type: 'button', text: 'Yes, cancel this booking' });
      confirmBtn.addEventListener('click', () => run(confirmBtn, err, async () => { await A.manage.serviceCancel(b.id, reason.value); await A.refresh(); say(`Booking ${b.ref} cancelled.`); if (dlg.open) dlg.close(); }));
      cancelBox = h('div', { class: 'msec', hidden: true }, h('p', { class: 'mhint', text: 'This frees the date. Any money paid is not refunded automatically: record the refund first if you are giving it back.' }), reason, h('div', { class: 'mact' }, confirmBtn));
      showCancel = h('button', { class: 'btn line', type: 'button', text: 'Cancel booking', 'aria-expanded': 'false' });
      showCancel.addEventListener('click', () => { cancelBox.hidden = !cancelBox.hidden; showCancel.setAttribute('aria-expanded', String(!cancelBox.hidden)); if (!cancelBox.hidden) reason.focus(); });
    }
    show(`${b.service}: ${b.name}`, note ? h('p', { class: 'mhint', role: 'status', text: note }) : null, kv,
      h('div', { class: 'msec' }, h('h3', { text: 'Payments' }), ...(payList.length ? payList : [h('p', { class: 'mhint', text: 'No payments recorded yet.' })]),
        h('div', { class: 'mgrid' }, amount, pmethod), pnote, h('div', { class: 'mact' }, addPay), h('p', { class: 'mhint', text: 'Use a minus sign for a refund.' })),
      showCancel ? h('div', { class: 'mact' }, showCancel) : null, cancelBox, err);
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
    const balance = Math.max(0, b.total - (b.paid || 0));
    const web = window.AlejoStay.website(b, FD.bookings), how = window.AlejoStay.paidWith(b);
    const err = h('p', { class: 'merr', role: 'alert' });
    const after = async (msg) => { await A.refresh(); say(msg); openStay(id, msg); };

    const kv = h('dl', { class: 'mkv' },
      [['Reference', b.ref], ['Status', STATUS[b.status] || b.status], ['Room', `${b.type}${b.roomNo ? ', room ' + b.roomNo : ', room not assigned'}`],
        ['Stay', `${FD.fmtDay(b.in)} to ${FD.fmtDay(b.out)} (${plural(b.nights, 'night', 'nights')})`], ['Source', b.src],
        ...(b.discount > 0 ? [['Price a night', `${FD.naira(b.rate)} (list price ${FD.naira(b.listRate)}, ${pct(b.discount)}% off)`]] : []),
        ['Total', FD.naira(b.total) + (b.discount > 0 ? ` after ${pct(b.discount)}% off` : '')], ['Paid', FD.naira(b.paid || 0)],
        ['Balance', balance > 0 ? FD.naira(balance) : b.total > 0 ? 'None: paid in full' : 'None'], ['Booked by', b.bookedBy || (b.source === 'telegram' ? 'The Telegram bot' : web ? 'The hotel website' : 'Not recorded')]]
        .concat(web ? [['Chose on website', web.name], ['Website reference', web.ref]] : [], how ? [['Paid by', how]] : [])
        .concat(b.rating ? [['Guest rating', b.rating + ' out of 5']] : [])
        .flatMap(([k, v]) => [h('dt', { text: k }), h('dd', { text: v })]));

    // room number
    const room = input({ type: 'text', maxlength: 20, autocomplete: 'off', value: b.roomNo, 'aria-label': 'Room number', placeholder: 'Room number' });
    const saveRoom = h('button', { class: 'btn line', type: 'button', text: 'Save room', disabled: b.status === 'checked_out' });
    saveRoom.addEventListener('click', () => run(saveRoom, err, async () => { await A.manage.room(b.id, room.value); await after(room.value.trim() ? `Room ${room.value.trim()} saved.` : 'Room number cleared.'); }));

    // payments
    const amount = input({ type: 'number', step: '100', inputmode: 'numeric', 'aria-label': 'Amount in naira', placeholder: 'Amount (₦)' });
    const method = select(METHODS, web && !web.confirmed ? web.method : undefined);   // ready for what they chose on the website; the amount is still typed
    method.setAttribute('aria-label', 'Payment method');
    const pnote = input({ type: 'text', maxlength: 200, 'aria-label': 'Payment note', placeholder: 'Note (optional)' });
    const addPay = h('button', { class: 'btn line', type: 'button', text: 'Record payment' });
    addPay.addEventListener('click', () => run(addPay, err, async () => {
      const v = Number(amount.value);
      if (!v) throw new Error('Enter the amount received. Use a minus sign for a refund.');
      await A.manage.pay(b.id, v, method.value, pnote.value);
      await after(v > 0 ? `Recorded ${FD.naira(v)}.` : `Recorded a refund of ${FD.naira(-v)}.`);
    }));
    const payList = (b.payments || []).map((p) => h('div', { class: 'mpay' },
      h('span', {}, `${p.amount < 0 ? 'Refund ' : ''}${FD.naira(Math.abs(p.amount))}`, h('small', { text: [window.AlejoStay.methodName(p.method), p.note].filter(Boolean).map((s) => ' ' + s).join(' ·') })),
      h('small', { text: new Date(p.at).toLocaleString('en-GB', { timeZone: ((window.Alejo && window.Alejo.hotel && window.Alejo.hotel() && window.Alejo.hotel().timezone) || 'Africa/Lagos'), day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' }) })));

    // a discount: type the rate, Alejo does the sums (booked or in-house stays only)
    let discountBox = null;
    if (b.status === 'booked' || b.status === 'checked_in') {
      const dpct = input({ type: 'number', min: '0', max: '100', step: '0.5', inputmode: 'decimal', value: b.discount ? pct(b.discount) : '', placeholder: '0', 'aria-label': 'Discount in percent' });
      const dwhy = input({ type: 'text', maxlength: 200, autocomplete: 'off', value: b.discountReason || '', placeholder: 'Reason (optional)', 'aria-label': 'Reason for the discount' });
      const dprice = h('p', { class: 'mprice', 'aria-live': 'polite' });
      const showCalc = () => { dprice.textContent = priceText(b.listRate, b.nights, dpct.value, b.paid || 0); };
      dpct.addEventListener('input', showCalc); showCalc();
      const apply = h('button', { class: 'btn line', type: 'button', text: b.discount > 0 ? 'Update discount' : 'Apply discount' });
      apply.addEventListener('click', () => run(apply, err, async () => {
        const d = Number(dpct.value) || 0;
        await A.manage.discount(b.id, d, dwhy.value);
        await after(d > 0 ? `${pct(d)}% off applied.` : 'Discount removed.');
      }));
      discountBox = h('div', { class: 'msec' }, h('h3', { text: 'Discount' }),
        b.discount > 0 ? h('p', { class: 'mhint', text: `${pct(b.discount)}% off, given by ${b.discountBy || 'staff'}${b.discountReason ? ': ' + b.discountReason : ''}.` }) : null,
        h('div', { class: 'mgrid' }, field('Discount (%)', dpct), field('Reason', dwhy)), dprice, h('div', { class: 'mact' }, apply));
    }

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
    let cancelBox = null;
    if (b.status === 'booked' && A.can('manager')) {                 // cancelling is a manager's call (the database enforces it too)
      const reason = input({ type: 'text', maxlength: 200, 'aria-label': 'Reason for cancelling', placeholder: 'Reason (optional), for example guest called' });
      const confirmBtn = h('button', { class: 'btn danger', type: 'button', text: 'Yes, cancel this booking' });
      confirmBtn.addEventListener('click', () => run(confirmBtn, err, async () => {
        await A.manage.cancel(b.id, reason.value); await A.refresh(); say(`Booking ${b.ref} cancelled.`); if (dlg.open) dlg.close();
      }));
      cancelBox = h('div', { class: 'msec', hidden: true }, h('p', { class: 'mhint', text: `This frees the room. The guest is not told automatically: reply to them in the Inbox if they asked.` }), reason, h('div', { class: 'mact' }, confirmBtn));
      const showCancel = h('button', { class: 'btn line', type: 'button', text: 'Cancel booking', 'aria-expanded': 'false' });
      showCancel.addEventListener('click', () => { cancelBox.hidden = !cancelBox.hidden; showCancel.setAttribute('aria-expanded', String(!cancelBox.hidden)); if (!cancelBox.hidden) reason.focus(); });
      actions.push(showCancel);
    }
    actions.push(h('button', { class: 'btn line', type: 'button', text: 'Print slip', onclick: () => openSlip(b) }));

    show(b.guest,
      note ? h('p', { class: 'mhint', role: 'status', text: note }) : null,
      kv,
      actions.length ? h('div', { class: 'mact' }, actions) : null, cancelBox,
      discountBox,
      h('div', { class: 'msec' }, h('h3', { text: 'Room number' }), h('div', { class: 'mact' }, room, saveRoom)),
      h('div', { class: 'msec' }, h('h3', { text: 'Payments' }),
        web && web.text ? h('p', { class: 'sd-note ' + (web.confirmed ? 'info' : 'warn') }, web.text,
          web.proof && !web.confirmed ? h('a', { href: web.proof, target: '_blank', rel: 'noopener noreferrer', text: ' Open the receipt (' + web.proof.split('/')[2] + ')' }) : null) : null,
        ...(payList.length ? payList : [h('p', { class: 'mhint', text: 'No payments recorded yet.' })]),
        h('div', { class: 'mgrid' }, amount, method), pnote, h('div', { class: 'mact' }, addPay), h('p', { class: 'mhint', text: 'Use a minus sign for a refund.' })),
      err);
  };

  /* ---------- the guest slip: 80 mm (or 58 mm) receipt paper, with a signature place for check-in and for check-out ---------- */
  const slipNode = (b) => {
    const facts = window.FD_FACTS || {}, hotel = (A.hotel && A.hotel()) || {}, me = (A.me && (A.me.name || A.me.email)) || '';
    const row = (k, v, cls) => h('div', { class: 'slip-row ' + (cls || '') }, h('span', { text: k }), h('span', { text: v }));
    const rule = () => h('hr', { class: 'slip-rule' });
    const owed = Math.max(0, b.total - (b.paid || 0));
    const sign = (label) => h('div', { class: 'slip-sign' }, h('b', { text: label }), h('div', { class: 'slip-line', text: 'Guest signature' }),
      h('div', { class: 'slip-meta' }, h('span', { text: 'Date and time:' }), h('span', { class: 'slip-fill' })), h('div', { class: 'slip-meta' }, h('span', { text: 'Staff:' }), h('span', { class: 'slip-fill' })));
    return h('div', { class: 'slip' },
      h('div', { class: 'slip-head' }, h('b', { text: facts.HOTEL_NAME || hotel.name || 'Hotel' }),
        facts.HOTEL_ADDRESS ? h('span', { text: facts.HOTEL_ADDRESS }) : null, facts.HOTEL_PHONE ? h('span', { text: 'Tel ' + facts.HOTEL_PHONE }) : null),
      rule(), row('GUEST SLIP', 'Ref ' + b.ref, 'strong'), rule(),
      row('Guest', b.guest), b.phone ? row('Phone', b.phone) : null,
      row('Room', `${b.type}${b.roomNo ? ' ' + b.roomNo : ''}`),
      row('Check-in', FD.fmtDay(b.in) + ' ' + b.in.slice(0, 4)), row('Check-out', FD.fmtDay(b.out) + ' ' + b.out.slice(0, 4)), row('Nights', String(b.nights)), rule(),
      row(`${b.nights} × ${FD.naira(b.listRate)}`, FD.naira(b.listRate * b.nights)),
      b.discount > 0 ? row(`Discount ${pct(b.discount)}%`, '−' + FD.naira(b.listRate * b.nights - b.total)) : null,
      row('TOTAL', FD.naira(b.total), 'strong'), row('Paid', FD.naira(b.paid || 0)),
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
  window.addEventListener('alejo:data', () => { renderBlocks(); renderServices(); });
  renderBlocks();
  renderServices();
})();
