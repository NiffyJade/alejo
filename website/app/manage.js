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
  let guard = null;                                           // asks before a half-filled form is thrown away
  const show = (t, ...nodes) => { guard = null; dlg.classList.remove('nb', 'ok'); title.textContent = t; body.replaceChildren(...nodes.filter(Boolean)); if (!dlg.open) dlg.showModal(); };   // filter: a missing optional part must not print as "null"
  const tryClose = () => { if (!guard || guard()) dlg.close(); };
  $('#mclose').addEventListener('click', tryClose);
  dlg.addEventListener('click', (e) => { if (e.target === dlg) tryClose(); });
  dlg.addEventListener('cancel', (e) => { if (guard && !guard()) e.preventDefault(); });          // the Escape key
  dlg.addEventListener('close', () => { if (!dlg.open) { guard = null; dlg.classList.remove('nb', 'ok'); } });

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
  // With getNights there is a third box, the agreed TOTAL, for all the rooms (getRooms, default one) over all their nights. Any total works: the
  // price a night is kept to 4 decimals (sql/067), so 100,000 over 3 nights is 33,333.3333 a night and still adds up to exactly 100,000.00.
  // Over several rooms an uneven share is fine too: 200,000 over 3 rooms is 66,666.66 for one and 66,666.67 for two. value() is then the price
  // a night of the cheaper rooms, bump() the number of rooms that pay one kobo more and bumpRate() their price a night.
  const discountPair = (getList, onChange, startMode, startValue, getNights, getRooms) => {
    const price = input({ type: 'number', min: '0', step: 'any', inputmode: 'decimal', placeholder: 'Optional', 'aria-label': 'Agreed price a night in naira' });
    const percent = input({ type: 'number', min: '0', max: '100', step: 'any', inputmode: 'decimal', placeholder: '0', 'aria-label': 'Discount in percent' });
    const total = getNights ? input({ type: 'number', min: '0', step: 'any', inputmode: 'decimal', placeholder: 'Optional', 'aria-label': 'Agreed total price in naira' }) : null;
    let mode = startMode || 'percent';
    ({ price, percent, total }[mode] || percent).value = startValue == null ? '' : String(startValue);
    const nights = () => (getNights ? Math.floor(Number(getNights())) || 0 : 0);
    const rooms = () => Math.max(1, getRooms ? Math.floor(Number(getRooms())) || 1 : 1);
    const kobo = (v) => Math.round(Number(v) * 100);
    const night4 = (k) => Math.round((k / nights()) * 100) / 10000;   // a room's total in kobo to its price a night, to 4 decimals
    let typedKey = '', typedRate = '';
    // a total was typed for so many rooms and nights; when they change afterwards, the price a night stays and the total follows
    const key = () => nights() + '|' + rooms();
    const settle = () => {
      if (mode === 'total' && typedKey && key() !== typedKey) { mode = 'price'; price.value = typedRate; mirror(); }
    };
    const typedTotal = () => (mode === 'total' && total && total.value !== '' && nights() > 0 ? kobo(total.value) : null);
    // each room's total in kobo: base for all, one kobo more for `bump` of them, so the rooms add up to the typed total exactly
    const share = () => { const k = typedTotal(), q = rooms(); if (k == null || !(k >= 0)) return null; const base = Math.floor(k / q); return { base, bump: k - base * q }; };
    const effMode = () => (mode === 'total' ? 'price' : mode);
    const value = () => {
      settle();
      if (mode === 'price') return price.value;
      if (mode === 'percent') return percent.value;
      if (!total || total.value === '' || !(nights() > 0)) return '';
      const sh = share();
      return sh ? String(night4(sh.base)) : 'x';
    };
    function mirror() {                                          // fill in the boxes that were not typed in
      const d = ST.discounted(getList(), effMode(), value()), blank = value() === '' || !d.ok, cheaper = !blank && d.percent > 0;
      if (mode !== 'percent') percent.value = blank ? '' : String(d.percent);
      if (mode !== 'price') price.value = cheaper ? String(d.rate) : '';
      if (total && mode !== 'total') total.value = cheaper && nights() > 0 ? String(Math.round(d.rate * rooms() * nights() * 100) / 100) : '';
    }
    price.addEventListener('input', () => { mode = 'price'; mirror(); onChange(); });
    percent.addEventListener('input', () => { mode = 'percent'; mirror(); onChange(); });
    if (total) total.addEventListener('input', () => { mode = 'total'; typedKey = key(); typedRate = ''; const v = value(); typedRate = v === 'x' ? '' : v; mirror(); onChange(); });
    mirror();
    return { price, percent, total, mirror, typed: () => mode, mode: effMode, value, bump: () => { settle(); const sh = mode === 'total' ? share() : null; return sh ? sh.bump : 0; },
      bumpRate: () => { settle(); const sh = mode === 'total' ? share() : null; return sh && sh.bump > 0 ? night4(sh.base + 1) : 0; },
      set: (m, v) => { mode = m; ({ price, percent, total }[m] || percent).value = v == null ? '' : String(v); mirror(); } };
  };
  window.AlejoPriceBoxes = discountPair;                        // the desk queue (desk-queue.js) uses the same three boxes

  /* Room numbers as tiles (sql/072): tap to give one, tap again to take it back. get() says what is wanted right now:
     { type, ci, co, max, others (numbers already chosen elsewhere on this form), exceptId (the stay being edited) }.
     picked is the list of chosen numbers, kept up to date in place. A number that becomes taken is dropped. */
  const numbersOf = (type) => ((FD.roomTypes.find((r) => r.name === type) || FD.roomTypesAll && FD.roomTypesAll.find((r) => r.name === type) || {}).numbers) || [];
  const first = (name) => String(name || '').trim().split(/\s+/)[0] || 'Guest';
  const roomTiles = ({ get, picked, onChange }) => {
    const count = h('small', { class: 'rp-count', 'aria-live': 'polite' }), grid = h('div', { class: 'rp-grid' }), hint = h('small', { class: 'mhint' });
    const el = h('div', { class: 'rp', role: 'group', 'aria-label': 'Room numbers' }, h('div', { class: 'rp-h' }, h('b', { text: 'Room number' }), count), grid, hint);
    const tiles = new Map();
    const paint = () => {
      const w = get();
      let list = ST.roomState(numbersOf(w.type), FD.bookings, w.ci, w.co, w.exceptId);
      picked.forEach((no) => { if (!list.some((x) => x.no === no)) list = list.concat({ no, taken: false, leaving: '' }); });   // typed before the list existed
      const others = w.others || new Set();
      for (let i = picked.length - 1; i >= 0; i -= 1) { const x = list.find((y) => y.no === picked[i]); if (x.taken || others.has(x.no)) picked.splice(i, 1); }
      picked.splice(Math.max(0, w.max));
      for (const [no, t] of tiles) if (!list.some((x) => x.no === no)) { t.btn.remove(); tiles.delete(no); }
      for (const x of list) {
        let t = tiles.get(x.no);
        if (!t) {
          const state = h('small', {}), btn = h('button', { class: 'rp-no', type: 'button', onclick: () => {
            const i = picked.indexOf(x.no), most = get().max;
            if (i >= 0) picked.splice(i, 1);
            else if (picked.length < most) picked.push(x.no);
            else if (most === 1) picked.splice(0, 1, x.no);
            else { hint.textContent = `${most} chosen already: tap one to let it go first.`; return; }
            hint.textContent = ''; paint(); if (onChange) onChange();
          } }, h('b', { text: x.no }), state);
          t = { btn, state }; tiles.set(x.no, t); grid.append(btn);
        }
        const on = picked.includes(x.no), elsewhere = others.has(x.no), off = x.taken || elsewhere;
        const word = on ? 'Chosen' : x.taken ? first(x.guest) : elsewhere ? 'Chosen above' : x.leaving ? 'Leaving' : 'Free';
        t.btn.disabled = off; t.btn.classList.toggle('on', on); t.btn.classList.toggle('taken', off);
        t.btn.setAttribute('aria-pressed', String(on));
        t.btn.setAttribute('aria-label', `Room ${x.no}, ${x.taken ? 'taken by ' + x.guest : word.toLowerCase()}`);
        t.state.textContent = word;
      }
      const free = list.filter((x) => !x.taken).length;
      count.textContent = `${free} of ${list.length} free` + (w.max > 1 ? ` · ${picked.length} of ${w.max} chosen` : '');
    };
    return { el, paint };
  };
  window.AlejoRoomTiles = roomTiles; window.AlejoHasNumbers = (type) => numbersOf(type).length > 0;
  const link = (text, onclick, label) => h('button', { class: 'mlink', type: 'button', text, 'aria-label': label || false, onclick });
  const stamp = (iso) => new Date(iso).toLocaleString('en-GB', { timeZone: ((A.hotel && A.hotel() && A.hotel().timezone) || 'Africa/Lagos'), day: 'numeric', month: 'short', hour: 'numeric', minute: '2-digit', hourCycle: 'h12' }).replace(/\b[ap]m\b/, (x) => x.toUpperCase());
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

  /* ---------- new booking: who, which room, payment ----------
     Three short steps in one dialog. Defaults do most of the work (tonight, one night, walk-in), Enter moves on, a returning guest is one
     tap, and the step names at the top double as a summary: tap one to go back and change it. Nothing is written until the last button. */
  // a row of choices where one is picked: real radio buttons, so arrows and screen readers work
  const chips = (name, legend, options, value, onChange) => {
    const radios = options.map(([v]) => h('input', { type: 'radio', name: 'nb-' + name, value: v }));
    radios.forEach((r) => { r.checked = r.value === value; r.addEventListener('change', () => { if (onChange) onChange(); }); });
    const el = h('fieldset', { class: 'nb-chips' }, h('legend', { text: legend }),
      h('div', {}, options.map(([, t], i) => h('label', { class: 'nb-chip' }, radios[i], h('span', { text: t })))));
    return { el,
      get value() { const c = radios.find((r) => r.checked); return c ? c.value : ''; },
      set value(v) { radios.forEach((r) => { r.checked = r.value === v; }); },
      focus: () => (radios.find((r) => r.checked) || radios[0]).focus() };
  };
  const initials = (name) => String(name || '').trim().split(/\s+/).slice(0, 2).map((w) => w.charAt(0).toUpperCase()).join('');

  /* The three pieces both booking forms (a room, or another service) are built from. */

  // step 1: name, phone, and past guests who match as you type (sql/037). A tap fills them in and moves on.
  const guestFields = ({ phoneHint, rooms, changed, matched, picked, cleared }) => {
    let guest = null, timer = null, seq = 0;
    const name = input({ type: 'text', maxlength: 80, autocomplete: 'off', enterkeyhint: 'next' });
    const phone = input({ type: 'tel', inputmode: 'tel', autocomplete: 'off', enterkeyhint: 'next' });
    const nameField = field('Guest name', name), phoneField = field('Phone number (optional)', phone, phoneHint);
    const matches = h('div', { class: 'nb-matches', 'aria-live': 'polite' });
    const card = h('div', { class: 'nb-guest', hidden: true });
    const clear = () => {
      guest = null; card.hidden = true; nameField.hidden = false; phoneField.hidden = false; name.value = ''; phone.value = '';
      cleared(); name.focus();
    };
    const pick = (g) => {
      guest = g; name.value = g.name; phone.value = g.phone ? String(g.phone).replace(/^\+234/, '0') : '';
      seq += 1; clearTimeout(timer); nameField.hidden = true; phoneField.hidden = !!g.phone; matches.replaceChildren();
      card.hidden = false;
      card.replaceChildren(h('span', { class: 'nb-av', 'aria-hidden': 'true', text: initials(g.name) }),
        h('div', {}, h('b', { text: g.name }),
          h('small', { text: [g.phone, g.stays ? plural(g.stays, 'stay', 'stays') : '', rooms && Number(g.usual_discount) > 0 ? pct(g.usual_discount) + '% off usually' : ''].filter(Boolean).join(' · ') }),
          g.notes ? h('p', { text: g.notes }) : null),
        link('Change', clear, 'Book a different guest'));
      if (picked) picked(g);
      changed();
    };
    const search = (q) => {
      clearTimeout(timer);
      if (guest || q.replace(/\s/g, '').length < 2) { seq += 1; matches.replaceChildren(); return; }
      timer = setTimeout(async () => {
        const n = ++seq;
        try {
          const rows = await A.guests.find(q);
          if (n !== seq || guest) return;
          matches.replaceChildren(...(rows.length ? [h('p', { class: 'nb-label', text: 'Stayed before? Tap to fill in' })].concat(rows.slice(0, 4).map((g) =>
            h('button', { class: 'nb-match', type: 'button', onclick: () => { pick(g); matched(); } },
              h('span', { class: 'nb-av', 'aria-hidden': 'true', text: initials(g.name) }),
              h('span', {}, h('b', { text: g.name }),
                h('small', { text: [g.phone, g.stays ? plural(g.stays, 'stay', 'stays') : 'no stays yet', rooms && g.last_room_type ? 'usually ' + g.last_room_type : ''].filter(Boolean).join(' · ') })))))
            : []));
        } catch (e) { if (n === seq) matches.replaceChildren(); }
      }, 220);
    };
    name.addEventListener('input', () => { search(name.value.trim()); changed(); });
    phone.addEventListener('input', () => { if (!guest) search(phone.value.trim().length >= 4 ? phone.value.trim() : name.value.trim()); });
    return { name, phone, pick, els: [card, nameField, phoneField, matches], get guest() { return guest; },
      typed: () => !!(name.value.trim() || phone.value.trim()),
      // what was already typed comes along when the desk switches between a room and a service
      carry: (c) => { if (!c) return; if (c.guest) pick(c.guest); else { name.value = c.name || ''; phone.value = c.phone || ''; } },
      check: () => (name.value.trim() ? null : { text: 'Type the guest’s name.', el: name }) };
  };

  // step 3: how much is paid now, how, and where the booking came from
  const moneyFields = ({ sources, total, changed, paidNow = 'none' }) => {
    const part = input({ type: 'number', min: '0', step: 'any', inputmode: 'decimal' });
    const partField = field('Amount paid now (₦)', part), balance = h('p', { class: 'nb-balance', 'aria-live': 'polite' });
    const how = chips('paid', 'Paid now', [['none', 'Nothing yet'], ['full', 'Full amount'], ['part', 'Part of it']], paidNow, () => { changed(); if (how.value === 'part') part.focus(); });
    const method = chips('method', 'Paid by', METHODS.slice(1), '');
    const source = chips('source', 'Booked through', sources, 'walk-in');
    const paid = () => (how.value === 'full' ? total() : how.value === 'part' ? Number(part.value) || 0 : 0);
    part.addEventListener('input', () => changed());
    return { els: [how.el, partField, method.el, balance, source.el], paid,
      method: () => (paid() > 0 ? method.value : ''), source: () => source.value,
      paint: (ok) => {
        const all = total(), now = paid();
        partField.hidden = how.value !== 'part'; method.el.hidden = how.value === 'none';
        balance.textContent = !ok || how.value !== 'part' || !(now > 0) ? '' : now > all ? `They are paying ${FD.naira(money0(now - all))} more than the total.` : now === all ? 'Paid in full.' : `${FD.naira(money0(all - now))} still to pay.`;
      },
      check: () => (how.value === 'part' && !(Number(part.value) > 0) ? { text: 'Type the amount paid.', el: part } : null) };
  };

  // the frame: the step names, one panel at a time, and the total with the buttons at the bottom.
  // paint(step) redraws the form and returns what the frame shows: said (under the step names), sum ({ total, note, warn } or nothing) and the button's words.
  const stepForm = ({ names, panels, paint, check, create, firstBox, filled }) => {
    let step = 0, reached = 0, saved = false;
    const err = h('p', { class: 'merr nb-err', role: 'alert' });
    const tabs = names.map((name, i) => h('button', { class: 'nb-tab', type: 'button', onclick: () => go(i) }, h('b', { text: name }), h('small', {})));
    const sumBox = h('div', { class: 'nb-sum', 'aria-live': 'polite' });
    const back = h('button', { class: 'btn line', type: 'button', text: 'Back', onclick: () => go(step - 1) });
    const submit = h('button', { class: 'btn nb-next', type: 'submit' });
    const scroller = h('div', { class: 'nb-scroll' }, panels);
    const render = () => {
      const p = paint(step);
      tabs.forEach((t, i) => {
        t.querySelector('small').textContent = i < step || (i !== step && i <= reached) ? p.said[i] || '' : '';
        t.classList.toggle('done', i < step); t.disabled = i > reached && i !== step + 1;
        if (i === step) t.setAttribute('aria-current', 'step'); else t.removeAttribute('aria-current');
      });
      sumBox.replaceChildren(...(p.sum && step > 0 ? [h('b', { text: p.sum.total }), h('small', { text: p.sum.note })] : []));
      sumBox.classList.toggle('warn', !!(p.sum && p.sum.warn) && step > 0);
      back.hidden = step === 0;
      submit.textContent = p.button[step];
    };
    const reveal = (n) => {
      const forward = n > step;
      step = n; reached = Math.max(reached, n);
      panels.forEach((p, i) => { p.hidden = i !== n; p.classList.toggle('from-left', !forward); });
      scroller.scrollTop = 0;
      render();
    };
    // the heading takes the focus on the later steps, so a second Enter cannot pick something or book
    const focusStep = () => { const box = step === 0 && firstBox(); if (box) box.focus(); else panels[step].querySelector('.nb-h').focus({ preventScroll: true }); };
    // go to a step, stopping at the first earlier one that is not finished
    const go = (n) => {
      err.textContent = '';
      for (let i = 0; i < n; i++) {
        const c = check(i);
        if (c) { if (step !== i) reveal(i); err.textContent = c.text; if (c.el) c.el.focus(); return; }
      }
      reveal(n); focusStep();
    };
    const form = h('form', { class: 'nb-form', novalidate: true, onsubmit: (e) => {
      e.preventDefault();
      if (step < 2) { go(step + 1); return; }
      for (let i = 0; i < 3; i++) if (check(i)) { go(i + 1); return; }
      run(submit, err, () => create(() => { saved = true; }));
    } },
      h('div', { class: 'nb-tabs', role: 'group', 'aria-label': 'Steps' }, tabs),
      scroller,
      h('div', { class: 'nb-foot' }, err, h('div', { class: 'nb-bar' }, sumBox, back, submit)));
    return { form, err, render, go,
      restart: () => { reached = 0; },
      resume: (n) => { reveal(n); focusStep(); },
      open: () => {
        show('New booking', form);
        dlg.classList.add('nb');
        guard = () => saved || !filled() || confirm('Discard this booking? What you have filled in will be lost.');
      } };
  };
  const stepHeading = (text) => h('h3', { class: 'nb-h', tabindex: '-1', text });
  const focusKind = (form) => { const r = form.querySelector('input[name="nb-kind"]:checked'); if (r) r.focus(); };

  const openNew = (prefill) => {
    const t0 = today(), MAX_NIGHTS = 90, BACK_DAYS = 7, MAX_QTY = 30, tBack = addDays(t0, -BACK_DAYS);   // a stay that began up to a week ago can still be written down (sql/056)
    const STEPS = ['Guest', 'Room', 'Payment'];
    let touched = false;                                            // the desk has chosen for themselves whether the guest is here or has left
    let autoLine = null;                                            // the room line that was given the guest's usual discount
    let frame = null;
    const render = () => frame.render();
    const f = {
      ci: input({ type: 'date', min: tBack, value: t0 }),
      nights: input({ type: 'number', min: '1', max: String(MAX_NIGHTS), step: '1', value: '1', inputmode: 'numeric', 'aria-label': 'Nights' }),
      co: input({ type: 'date', min: addDays(t0, 1), value: addDays(t0, 1) }),
      room: input({ type: 'text', maxlength: 20, autocomplete: 'off' }),
      now: h('input', { type: 'checkbox' }),
      left: h('input', { type: 'checkbox' }),
      dreason: input({ type: 'text', maxlength: 200, autocomplete: 'off' }),
    };
    const money = moneyFields({ sources: [['walk-in', 'Walk-in'], ['phone', 'Phone call'], ['booking.com', 'Booking.com'], ['online', 'Online'], ['other', 'Other']], total: () => quoteNow().total, changed: () => render(), paidNow: 'full' });   // a room is usually paid for at the desk, so "Full amount" is ticked to begin with
    const who = guestFields({ phoneHint: 'Finds them next time and links their Telegram.', rooms: true, changed: () => render(), matched: () => frame.go(1), picked: () => giveUsual(),
      cleared: () => { if (autoLine) { autoLine.setPrice(false); autoLine = null; } frame.restart(); render(); } });

    /* ----- rooms: a line per room type chosen (a second line of one type when its dates or price differ) ----- */
    const lines = [], box = h('div', { class: 'nb-lines' });
    const listOf = (name) => (FD.roomTypes.find((r) => r.name === name) || {}).rate || 0;
    const quoteNow = () => ST.quote(lines.map((l) => ({ type: l.type, qty: l.qty, mode: l.d.mode(), value: l.d.value(), bump: l.d.bump(), bumpRate: l.d.bumpRate(), nights: l.nights.value, checkIn: l.arrives.value })), FD.roomTypes, Number(f.nights.value) || 0, f.ci.value);
    // free rooms for a date range, asked once per range while the form is open
    const freeCache = new Map();
    const freeOf = (type, ci, co) => {
      if (!ci || !co || co <= ci) return null;
      const k = ci + '|' + co;
      if (!freeCache.has(k)) {
        const entry = { rows: null };
        freeCache.set(k, entry);
        A.manage.availability(ci, co).then((rows) => { entry.rows = rows; if (frame.form.isConnected) render(); }).catch(() => { setTimeout(() => freeCache.delete(k), 4000); });
      }
      const rows = freeCache.get(k).rows;
      return rows ? (rows.find((x) => x.room_type === type) || {}).free || 0 : null;
    };
    const stepper = (label, value, onDown, onUp, atMax) => h('div', { class: 'nb-stepper', role: 'group', 'aria-label': label },
      h('button', { type: 'button', text: '−', 'aria-label': 'One less: ' + label, onclick: onDown }),
      h('b', { text: String(value), 'aria-live': 'polite' }),
      h('button', { type: 'button', text: '+', 'aria-label': 'One more: ' + label, disabled: atMax, onclick: onUp }));
    const ofType = (type) => lines.filter((l) => l.type === type);
    const addLine = (type) => {
      const nights = input({ type: 'number', min: '1', max: String(MAX_NIGHTS), step: '1', inputmode: 'numeric', 'aria-label': 'How many nights these rooms stay' });
      const arrives = input({ type: 'date', min: tBack, 'aria-label': 'Day these rooms arrive' });
      // the agreed TOTAL is for all the rooms of this line over all its nights (the line's own nights, else the booking's)
      let line = null;
      const lineNights = () => (Math.floor(Number(nights.value)) >= 1 ? Math.floor(Number(nights.value)) : Math.floor(Number(f.nights.value)) || 0);
      const d = discountPair(() => listOf(type), () => render(), undefined, undefined, lineNights, () => (line ? line.qty : 1));
      line = { type, qty: 1, nights, arrives, d, picked: [], stay: ['', ''], head: h('b', {}), priceNote: h('small', {}), datesNote: h('small', { class: 'mhint' }), warn: h('small', { class: 'nb-warn' }), count: h('span', {}) };
      // rare cases stay out of sight until asked for; closing one puts the room back on the booking's dates or the normal price
      const datesBtn = link('Different dates', () => line.setDates(true), `Different dates for ${type}`);
      const priceBtn = link('Change price', () => line.setPrice(true), `Change the price of ${type}`);
      const datesPanel = h('div', { class: 'mpanel', hidden: true }, h('div', { class: 'mgrid' }, field('This room arrives', arrives, 'Leave blank for the booking check-in.'), field('Stays (nights)', nights, 'Leave blank for the booking nights.')),
        line.datesNote, link('Same dates as the booking', () => line.setDates(false)));
      const pricePanel = h('div', { class: 'mpanel', hidden: true }, h('div', { class: 'mgrid three' }, field('Agreed total (₦)', d.total, 'All these rooms, all nights.'), field('Agreed price a night (₦)', d.price), field('Discount (%)', d.percent)),
        link('Use the normal price', () => line.setPrice(false)));
      line.setDates = (on) => { datesPanel.hidden = !on; datesBtn.hidden = on; if (on) arrives.focus(); else { arrives.value = ''; nights.value = ''; } render(); };
      line.setPrice = (on, quiet) => { pricePanel.hidden = !on; priceBtn.hidden = on; if (on && !quiet) d.price.focus(); else if (!on) d.set('percent', ''); render(); };
      line.isOpen = () => !datesPanel.hidden || !pricePanel.hidden;
      line.remove = () => { lines.splice(lines.indexOf(line), 1); line.el.remove(); line.deal.remove(); if (autoLine === line) autoLine = null; };
      // the price boxes are offered on the room step and again on the payment step: the same boxes, moved to whichever step is showing
      line.dealHead = h('b', {}); line.dealWarn = h('small', { class: 'nb-warn' });
      line.deal = h('div', { class: 'nb-line' }, line.dealHead, line.dealWarn);
      line.showPrice = (paying) => {
        priceBtn.textContent = paying ? 'Add a discount or agreed price' : 'Change price';
        if (paying && priceBtn.parentNode !== line.deal) line.deal.append(priceBtn, pricePanel);
        else if (!paying && priceBtn.parentNode !== opts) { opts.insertBefore(priceBtn, line.split); line.el.append(pricePanel); }
      };
      line.split = link('Add another with different dates or price', () => { const l = addLine(type); l.setDates(true); }, `Add another ${type} with different dates or price`);
      line.drop = link('Remove', () => { line.remove(); render(); }, `Remove ${type}`);
      const opts = h('div', { class: 'mroom-opts' }, datesBtn, priceBtn, line.split, line.drop);
      line.el = h('div', { class: 'nb-line' },
        h('div', { class: 'nb-line-h' }, h('div', {}, line.head, line.priceNote), line.count),
        line.warn,
        (line.tiles = numbersOf(type).length ? roomTiles({ picked: line.picked, onChange: () => render(), get: () => ({ type, ci: line.stay[0], co: line.stay[1], max: line.qty,
          others: new Set(lines.filter((l) => l !== line && l.type === type && l.stay[0] < line.stay[1] && l.stay[1] > line.stay[0]).flatMap((l) => l.picked)) }) }) : null) && line.tiles.el,
        opts,
        datesPanel, pricePanel);
      nights.addEventListener('input', () => render());
      arrives.addEventListener('input', () => render());
      lines.push(line); box.append(line.el); dealBox.append(line.deal);
      if (lines.length === 1) giveUsual();
      return line;
    };
    // the returning guest's usual discount goes on the first room chosen, and comes off again if they turn out to be someone else
    const giveUsual = () => {
      const d = who.guest ? Number(who.guest.usual_discount) : 0, line = lines[0];
      if (!(d > 0) || !line || autoLine) return;
      autoLine = line; line.d.set('percent', pct(d)); line.setPrice(true, true);
    };

    /* ----- step 2: dates and room tiles ----- */
    // check-in, nights and check-out move together: change any one and the others follow
    const sync = (from) => {
      if (!f.ci.value) { render(); return; }
      if (from === 'co' && f.co.value) f.nights.value = String(Math.min(MAX_NIGHTS, Math.max(1, nightsTo(f.ci.value, f.co.value))));
      const n = Math.min(MAX_NIGHTS, Math.floor(Number(f.nights.value) || 0));
      if (n >= 1) f.co.value = addDays(f.ci.value, n);
      f.co.min = addDays(f.ci.value, 1);
      render();
    };
    f.ci.addEventListener('change', () => sync('ci'));
    f.co.addEventListener('change', () => sync('co'));
    f.nights.addEventListener('input', () => sync('nights'));
    const nudge = (by) => { f.nights.value = String(Math.min(MAX_NIGHTS, Math.max(1, (Math.floor(Number(f.nights.value)) || 1) + by))); sync('nights'); };
    const dates = h('div', { class: 'nb-dates' },
      field('Arrives', f.ci),
      h('div', { class: 'mfield nb-nights' }, h('span', { text: 'Nights' }), h('div', { class: 'nb-stepper wide' },
        h('button', { type: 'button', text: '−', 'aria-label': 'One night less', onclick: () => nudge(-1) }), f.nights,
        h('button', { type: 'button', text: '+', 'aria-label': 'One night more', onclick: () => nudge(1) }))),
      field('Leaves', f.co));
    // one tile per room type: tap to take one, tap again to let it go, and count up or down on the tile
    const tiles = FD.roomTypes.map((r) => {
      const state = h('span', { class: 'nb-free' });
      const tag = h('span', { class: 'nb-tag', text: 'Their usual', hidden: true });
      const toggleRoom = () => {
        const mine = ofType(r.name);
        if (mine.length) mine.forEach((l) => l.remove()); else addLine(r.name);
        frame.err.textContent = ''; render();
      };
      const pickBtn = h('button', { class: 'nb-pick', type: 'button', onclick: toggleRoom },
        h('span', { class: 'nb-tname', text: r.name }), h('span', { class: 'nb-price' }, h('b', { text: FD.naira(r.rate) }), ' a night'), state, tag);
      const count = h('div', { class: 'nb-count' });
      return { r, el: h('div', { class: 'nb-tile' }, pickBtn, count), pickBtn, state, tag, count };
    });
    const tileBox = h('div', { class: 'nb-tiles' }, tiles.map((t) => t.el));
    const reasonField = field('Reason for the discount (optional)', f.dreason);
    const dealBox = h('div', { class: 'nb-lines' });
    let atStep = 0;

    /* ----- step 3: payment ----- */
    const total = h('div', { class: 'nb-total' });
    const toggle = (box_, title, hint) => h('label', { class: 'nb-switch' }, h('span', {}, h('b', { text: title }), h('small', { text: hint })), box_, h('i', { 'aria-hidden': 'true' }));
    const nowRow = toggle(f.now, 'Check them in now', 'The guest is here');
    const leftRow = toggle(f.left, 'They have already left', 'Record the stay as checked out');
    const lateNote = h('p', { class: 'mhint', hidden: true, text: 'This stay began before today. It is saved with its real dates and marked as entered late, which the manager can see.' });
    const roomField = field('Room number (optional)', f.room);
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
    f.now.addEventListener('change', () => { touched = true; render(); });
    f.left.addEventListener('change', () => { touched = true; render(); });

    const range = (ci, co) => `${FD.fmtDay(ci)} to ${FD.fmtDay(co)}`;
    // the first room line that asks for more than is free on its own nights (never for days already gone: see sql/056)
    const shortage = (q) => {
      const need = ST.needs(q.rows);
      for (let i = 0; i < q.rows.length; i++) {
        const r = q.rows[i], free = freeOf(r.type, r.ci, r.co);
        if (free != null && r.ci >= t0 && need[i] > free) return { i, text: free ? `Only ${free} ${r.type} free, ${range(r.ci, r.co)}.` : `No ${r.type} free, ${range(r.ci, r.co)}.` };
      }
      return null;
    };
    // why a line's price is refused
    const badPrice = (l, r) => (l.d.typed() === 'total' ? `The total must be from 0 to ${FD.naira(r.list * r.qty * r.nights)}.` : `The price must be from 0 to ${FD.naira(r.list)} a night.`);
    const paint = (step) => {
      atStep = step;
      syncState();
      const q = quoteNow(), ci = f.ci.value, co = f.co.value, past = !!ci && ci < t0, n = Math.floor(Number(f.nights.value) || 0);
      const short = shortage(q), need = ST.needs(q.rows);

      for (const t of tiles) {
        const mine = ofType(t.r.name), count = mine.reduce((s, l) => s + l.qty, 0), free = freeOf(t.r.name, ci, co);
        const full = free === 0 && !past && !count;
        t.el.classList.toggle('on', count > 0); t.el.classList.toggle('full', full);
        t.pickBtn.disabled = full; t.pickBtn.setAttribute('aria-pressed', String(count > 0));
        t.state.textContent = free == null ? 'Checking…' : past ? '' : free === 0 ? 'Full' : `${free} free`;
        t.state.classList.toggle('low', !past && free != null && free > 0 && free <= 1);
        t.tag.hidden = !(who.guest && who.guest.last_room_type === t.r.name);
        const max = !past && free != null ? Math.min(MAX_QTY, free) : MAX_QTY;
        // the count buttons are kept in place while they are used, so keyboard focus is not lost
        const key = count ? `${mine.length}:${count}:${count >= max}` : '';
        if (t.count.dataset.k !== key) {
          const had = t.count.contains(document.activeElement) ? document.activeElement.getAttribute('aria-label') : null;
          t.count.dataset.k = key;
          t.count.replaceChildren(...(!count ? [] : mine.length > 1 ? [h('span', { class: 'nb-many', text: `${count} chosen` })]
            : [stepper(`${t.r.name} rooms`, count,
              () => { if (mine[0].qty > 1) mine[0].qty -= 1; else { mine[0].remove(); t.pickBtn.focus(); } render(); },
              () => { mine[0].qty += 1; frame.err.textContent = ''; render(); }, count >= max)]));
          if (had) { const again = [...t.count.querySelectorAll('button')].find((b) => b.getAttribute('aria-label') === had && !b.disabled) || t.count.querySelector('button') || t.pickBtn; again.focus(); }
        }
      }

      q.rows.forEach((r, i) => {
        const l = lines[i], two = ofType(l.type).length > 1;
        l.head.textContent = `${r.qty} × ${l.type}`;
        l.d.mirror();                                              // the total follows the rooms and nights
        l.priceNote.textContent = !r.nightsOk ? 'The nights must be a whole number from 1 to 90.' : !r.checkInOk ? 'Choose the day these rooms arrive.' : !r.ok ? badPrice(l, r)
          : r.bump > 0 ? `${r.qty} rooms for ${plural(r.nights, 'night', 'nights')} = ${FD.naira(r.total)}, about ${FD.naira(Math.round(r.total / r.qty / r.nights * 100) / 100)} a room a night (${pct(Math.round((1 - r.total / r.qty / r.nights / r.list) * 10000) / 100)}% off). ${r.qty - r.bump} ${r.qty - r.bump === 1 ? 'room pays' : 'rooms pay'} ${FD.naira(Math.round(r.rate * r.nights * 100) / 100)}, ${r.bump} pay${r.bump === 1 ? 's' : ''} ${FD.naira(Math.round(r.bumpRate * r.nights * 100) / 100)}, so it adds up exactly.`
          : Math.round(r.rate * 100) / 100 !== r.rate ? `${r.qty > 1 ? r.qty + ' rooms, ' : ''}${plural(r.nights, 'night', 'nights')} = ${FD.naira(r.total)}, about ${FD.naira(Math.round(r.rate * 100) / 100)} a room a night (${pct(r.percent)}% off). It adds up exactly.`
          : `${r.qty > 1 ? r.qty + ' rooms × ' : ''}${FD.naira(r.rate)} × ${plural(r.nights, 'night', 'nights')} = ${FD.naira(r.total)}${r.rate < r.list ? ` (${pct(r.percent)}% off)` : ''}`;
        l.datesNote.textContent = r.ci && r.co && r.nightsOk && r.checkInOk ? `Arrives ${FD.fmtDay(r.ci)}, leaves ${FD.fmtDay(r.co)} (${plural(r.nights, 'night', 'nights')}).` : '';
        const free = freeOf(r.type, r.ci, r.co);
        l.warn.textContent = free != null && r.ci >= t0 && need[i] > free ? (free ? `Only ${free} free on these nights.` : 'None free on these nights.') : '';
        const max = r.ci >= t0 && free != null ? Math.min(MAX_QTY, free) : MAX_QTY;
        l.count.replaceChildren(...(two ? [stepper(`${l.type} rooms on this line`, l.qty, () => { if (l.qty > 1) l.qty -= 1; else l.remove(); render(); }, () => { l.qty += 1; render(); }, l.qty >= max)] : []));
        l.drop.hidden = !two;
        l.dealHead.textContent = `${r.qty} × ${l.type}`; l.dealWarn.textContent = r.ok ? '' : badPrice(l, r); l.showPrice(step === 2);
        l.stay = [r.ci, r.co]; if (l.tiles) l.tiles.paint();
        l.split.hidden = !l.isOpen() || (two && ofType(l.type)[0] !== l);   // only for someone already changing dates or price
      });
      reasonField.hidden = !q.rows.some((r) => r.ok && r.rate < r.list);
      roomField.hidden = q.rooms > 1 || lines.some((l) => l.tiles);   // numbers are chosen as tiles with the room (step 2); the typed box is for types without them

      total.replaceChildren(h('small', { text: 'Total' }), h('strong', { text: FD.naira(q.total) }),
        h('ul', {}, q.rows.map((r) => h('li', {}, h('span', { text: `${r.qty} × ${r.type}, ${plural(r.nights, 'night', 'nights')}${r.own && r.ci && r.co ? `, ${range(r.ci, r.co)}` : ''}${r.rate < r.list ? `, ${pct(r.percent)}% off` : ''}` }), h('b', { text: FD.naira(r.total) })))));
      money.paint(q.ok);

      const gone = f.left.checked && !leftRow.hidden, here = f.now.checked && !nowRow.hidden;
      return {
        said: [who.name.value.trim(), q.rooms ? `${plural(q.rooms, 'room', 'rooms')}, ${plural(n, 'night', 'nights')}` : ''],
        sum: q.rooms ? { total: FD.naira(q.total), note: short ? short.text : `${plural(q.rooms, 'room', 'rooms')} · ${ci && co ? range(ci, co).replace(/ /g, '\u00a0') : ''}`, warn: !!short } : null,
        button: ['Choose room', 'Payment', gone ? 'Record stay' : here ? 'Book and check in' : q.rooms > 1 ? `Book ${q.rooms} rooms` : 'Create booking'],
      };
    };

    // what is still missing on a step: the words and the box to put the cursor in
    const check = (i) => {
      if (i === 0) return who.check();
      if (i === 1) {
        const q = quoteNow(), nights = Number(f.nights.value);
        if (!f.ci.value || f.ci.value < tBack) return { text: `Choose the day they arrive, no earlier than ${FD.fmtDay(tBack)}.`, el: f.ci };
        if (!Number.isInteger(nights) || nights < 1 || nights > MAX_NIGHTS) return { text: 'The nights must be a whole number from 1 to 90.', el: f.nights };
        if (!lines.length) return { text: 'Choose a room.', el: (tiles.find((t) => !t.pickBtn.disabled) || tiles[0] || {}).pickBtn };
        const odd = q.rows.find((r) => !r.nightsOk || !r.checkInOk);
        if (odd) return { text: `Check the dates of ${odd.type}: the nights are a whole number from 1 to 90 and the arrival is a real day, or leave them blank for the booking's dates.` };
        const bad = atStep !== 2 && q.rows.find((r) => !r.ok);             // on the payment step the price is checked there, where its boxes are
        if (bad) return { text: `Check the price of ${bad.type}: ${badPrice(lines[q.rows.indexOf(bad)], bad)[0].toLowerCase()}${badPrice(lines[q.rows.indexOf(bad)], bad).slice(1)}` };
        const short = shortage(q);
        return short ? { text: short.text + ' Choose fewer, another room type or other dates.' } : null;
      }
      const rows = quoteNow().rows, at = rows.findIndex((r) => !r.ok);
      if (at >= 0) { const why = badPrice(lines[at], rows[at]); return { text: `Check the price of ${rows[at].type}: ${why[0].toLowerCase()}${why.slice(1)}`, el: lines[at].d.price }; }
      return money.check();
    };
    const create = async (saved) => {
      const q = quoteNow();
      const rooms = lines.flatMap((l) => {
        const v = l.d.value(), bump = l.d.bump(), o = { type: l.type, qty: l.qty - bump };
        if (l.nights.value !== '') o.nights = Math.floor(Number(l.nights.value));
        if (l.arrives.value !== '') o.check_in = l.arrives.value;
        if (v !== '') o[l.d.mode() === 'price' ? 'price' : 'discount'] = Number(v);
        // an agreed total that does not split evenly: some rooms of the line pay one kobo more for the stay
        const parts = bump > 0 ? [o, Object.assign({}, o, { qty: bump, price: l.d.bumpRate() })].filter((x) => x.qty > 0) : [o];
        let used = 0;                                              // the chosen numbers are dealt out over the parts, one a room
        return parts.map((p) => { const mine = l.picked.slice(used, used + p.qty); used += p.qty; return mine.length ? Object.assign({}, p, { numbers: mine }) : p; });
      });
      const here = f.now.checked && !nowRow.hidden, gone = f.left.checked && !leftRow.hidden;
      if (q.rows.some((r) => r.ci && r.ci < t0) && !here && !gone) throw new Error('This stay began before today. Switch on "Check them in now" or "They have already left", or choose a later day.');
      const paid = money.paid();
      const base = { name: who.name.value, phone: who.phone.value, ci: q.rooms === 1 ? q.rows[0].ci : f.ci.value, co: q.rooms === 1 ? q.rows[0].co : f.co.value, source: money.source(), checkInNow: here && (q.rooms > 1 || q.rows[0].ci <= t0), left: gone,
        paid, method: money.method(), guestId: who.guest ? who.guest.id : null, discountReason: f.dreason.value };
      let r;
      try {
        r = q.rooms === 1
          ? await A.manage.create(Object.assign(base, { type: rooms[0].type, room: lines[0].tiles ? lines[0].picked[0] || '' : f.room.value, discount: rooms[0].discount || 0, price: rooms[0].price }))
          : await A.manage.createGroup(Object.assign(base, { rooms }));
      } catch (x) {
        if (x.reason === 'sold_out') { freeCache.clear(); if (q.rooms > 1) x.message += ' Nothing was booked.'; render(); }
        if (x.reason === 'room_taken') { await A.refresh(); render(); x.message += ' Nothing was booked: choose another number.'; }
        throw x;
      }
      saved();
      const ready = A.refresh();
      say(q.rooms > 1 ? `Booked ${q.rooms} rooms for ${r.guest_name}.` : `Booked ${r.guest_name}, reference ${r.ref}.`);
      const into = q.rooms > 1 ? ` into ${q.rooms} rooms` : '';
      showDone(gone ? 'All recorded' : 'Congratulations!', r.guest_name,
        gone ? `’s stay${q.rooms > 1 ? ` in ${q.rooms} rooms` : ''} has been saved as checked out.` : here ? ` has been booked${into} and checked in.` : ` has been booked${into}.`,
        ready, () => { const stay = FD.bookings.find((x) => x.id === r.booking_id); return stay ? { make: () => slipNode(stay), about: STAY_SLIP } : null; });
    };

    // switching to a service keeps what was typed about the guest; chosen rooms do not come along, so ask first
    const leave = () => (lines.length && !confirm('Switch what you are booking? The rooms you chose will be cleared.') ? null : { name: who.name.value, phone: who.phone.value, guest: who.guest });
    const panels = [
      h('section', { class: 'nb-step' }, stepHeading('Who is staying?'), kindChips('room', leave), who.els),
      h('section', { class: 'nb-step', hidden: true }, stepHeading('Which room?'), dates, tileBox, box),
      h('section', { class: 'nb-step', hidden: true }, stepHeading('Payment'), total, dealBox, reasonField, money.els, nowRow, leftRow, lateNote, roomField),
    ];
    const returning = !!(prefill && prefill.guest);
    frame = stepForm({ names: STEPS, panels, paint, check, create, firstBox: () => (who.guest ? null : who.name), filled: () => !!lines.length || (!returning && who.typed()) });
    frame.open();
    sync('ci');
    if (returning) { who.pick(prefill.guest); frame.resume(1); return; }
    who.carry(prefill && prefill.carry);
    if (prefill && prefill.carry) focusKind(frame.form); else who.name.focus();
  };


  /* ---------- other bookings: event hall, gym, pool ... (sql/025_services.sql; rules in service-core.js) ---------- */
  const V = window.AlejoSvc;
  const hasServices = () => !!(FD.services || []).length;
  // "What is being booked?" sits on the first step of either form; it appears only when the hotel has services.
  // leave() hands over what was typed, or null to stay where we are.
  const openBooking = (kind, carry) => (kind.startsWith('svc:') ? openNewService(kind.slice(4), carry) : openNew({ carry }));
  const kindChips = (current, leave) => {
    if (!hasServices()) return null;
    const c = chips('kind', 'What is being booked?', [['room', 'Room']].concat(FD.services.map((s) => ['svc:' + s.id, s.name])), current, () => {
      const carry = leave();
      if (carry) openBooking(c.value, carry); else c.value = current;
    });
    return c.el;
  };
  const at12 = (t) => { const [h, m] = t.split(':'); return `${h % 12 || 12}:${m} ${h < 12 ? 'AM' : 'PM'}`; };   // "14:00" is read as 2:00 PM
  const when = (b) => `${b.start === b.end ? FD.fmtDay(b.start) : FD.fmtDay(b.start) + ' to ' + FD.fmtDay(b.end)}${b.startTime ? ', ' + at12(b.startTime) + (b.endTime ? ' to ' + at12(b.endTime) : '') : ''}`;
  const payChip = (b) => (b.amount <= 0 ? ['', ''] : b.paid >= b.amount ? ['pos', 'Paid in full'] : b.paid > 0 ? ['part', 'Paid ' + FD.naira(b.paid)] : ['neg', 'Unpaid']);

  // the same three steps as a room: who, when, payment
  const openNewService = (svcId, carry) => {
    const svc = (FD.services || []).find((s) => s.id === svcId);
    if (!svc) { openNew(); return; }
    const t0 = today(), U = V.unitOf(svc.unit), asksQty = V.asksQuantity(svc.unit), spans = V.asksEndDate(svc.unit), timed = V.asksTimes(svc.unit), MAX_QTY = 10000;
    let frame = null;
    let custom = false;                                              // the desk agreed another price, typed in step 3
    const render = () => frame.render();
    const f = {
      start: input({ type: 'date', min: t0, value: t0 }),
      end: input({ type: 'date', min: t0, value: t0 }),
      st: input({ type: 'time' }), et: input({ type: 'time' }),
      qty: input({ type: 'number', min: '1', max: String(MAX_QTY), step: '1', value: '1', inputmode: 'numeric', 'aria-label': U.ask }),
      amount: input({ type: 'number', min: '0', step: 'any', inputmode: 'decimal', 'aria-label': 'Agreed amount in naira' }),
      notes: input({ type: 'text', maxlength: 300, autocomplete: 'off' }),
    };
    const qty = () => (asksQty ? Math.min(MAX_QTY, Math.max(1, Math.floor(Number(f.qty.value) || 1))) : 1);
    const endDay = () => V.endFor(svc.unit, f.start.value, qty(), f.end.value);
    const listAmount = () => V.amountFor(svc.price, qty());
    const amount = () => (custom && f.amount.value !== '' ? Number(f.amount.value) : listAmount());
    const span = (s, e) => (s === e ? FD.fmtDay(s) : `${FD.fmtDay(s)} to ${FD.fmtDay(e)}`);
    const clash = () => (svc.exclusive && f.start.value ? V.clashFor(FD.svcBookings, svc.id, f.start.value, endDay()) : null);
    const taken = (b) => `${svc.name} is already booked ${b.start === b.end ? 'on ' + FD.fmtDay(b.start) : 'from ' + FD.fmtDay(b.start) + ' to ' + FD.fmtDay(b.end)} (${b.name}).`;

    const money = moneyFields({ sources: [['walk-in', 'Walk-in'], ['phone', 'Phone call'], ['online', 'Online'], ['other', 'Other']], total: () => amount(), changed: () => render() });
    const who = guestFields({ phoneHint: null, rooms: false, changed: () => render(), matched: () => frame.go(1), cleared: () => { frame.restart(); render(); } });

    /* ----- step 2: when ----- */
    const nudge = (by) => { f.qty.value = String(Math.min(MAX_QTY, Math.max(1, qty() + by))); render(); };
    const qtyField = asksQty ? h('div', { class: 'mfield nb-nights' }, h('span', { text: U.ask }), h('div', { class: 'nb-stepper wide' },
      h('button', { type: 'button', text: '−', 'aria-label': 'One less', onclick: () => nudge(-1) }), f.qty,
      h('button', { type: 'button', text: '+', 'aria-label': 'One more', onclick: () => nudge(1) }))) : null;
    const dates = h('div', { class: 'nb-dates two' + (asksQty ? ' count' : '') }, field(spans ? 'First day' : V.quantityMakesEnd(svc.unit) ? 'Starts' : 'Date', f.start), spans ? field('Last day', f.end) : qtyField);
    const times = timed ? h('div', { class: 'nb-dates two' }, field('Starts at (optional)', f.st), field('Ends at (optional)', f.et)) : null;
    const avail = h('p', { class: 'nb-avail', 'aria-live': 'polite' });
    const booked = h('p', { class: 'mhint' });
    // the days already spoken for, so another one can be offered straight away
    const next = svc.exclusive ? (FD.svcBookings || []).filter((b) => b.serviceId === svc.id && b.end >= t0).sort((a, b) => a.start.localeCompare(b.start)).slice(0, 4) : [];
    booked.textContent = next.length ? `Already booked: ${next.map((b) => span(b.start, b.end)).join(', ')}.` : '';
    booked.hidden = !next.length;
    // a last day left behind by a later first day moves up with it
    f.start.addEventListener('input', () => { if (spans && f.start.value && f.end.value < f.start.value) f.end.value = f.start.value; render(); });
    [f.end, f.qty, f.st, f.et].forEach((el) => el.addEventListener('input', () => render()));

    /* ----- step 3: payment ----- */
    const total = h('div', { class: 'nb-total' });
    const agreedPanel = h('div', { class: 'mpanel', hidden: true }, field('Agreed amount (₦)', f.amount, 'For the whole booking.'), link('Use the normal price', () => setAgreed(false)));
    const agreedBtn = link('Agreed a different price?', () => setAgreed(true));
    const setAgreed = (on) => { custom = on; agreedPanel.hidden = !on; agreedBtn.hidden = on; if (on) f.amount.focus(); else f.amount.value = ''; render(); };
    f.amount.addEventListener('input', () => render());

    const paint = () => {
      const s = f.start.value, e = endDay(), hit = clash(), days = s && e ? span(s, e) : '';
      f.end.min = s || t0;
      avail.textContent = hit ? taken(hit) : !s ? '' : svc.exclusive ? `${svc.name} is free on ${days}.` : V.quantityMakesEnd(svc.unit) ? `Runs from ${FD.fmtDay(s)} to ${FD.fmtDay(e)}.` : '';
      avail.hidden = !avail.textContent;
      avail.classList.toggle('clash', !!hit);
      avail.classList.toggle('ok', !hit && !!svc.exclusive);

      const list = listAmount(), now = amount();
      total.replaceChildren(h('small', { text: 'Total' }), h('strong', { text: FD.naira(now) }),
        h('ul', {}, h('li', {}, h('span', { text: [svc.name, asksQty ? V.countWord(svc.unit, qty()) : '', days].filter(Boolean).join(', ') }), h('b', { text: FD.naira(list) })),
          now !== list ? h('li', {}, h('span', { text: 'Agreed price' }), h('b', { text: FD.naira(now) })) : null));
      money.paint(true);
      return {
        said: [who.name.value.trim(), days],
        sum: { total: FD.naira(now), note: hit ? 'Already booked on these days.' : `${svc.name} · ${days.replace(/ /g, '\u00a0')}`, warn: !!hit },
        button: ['Choose date', 'Payment', 'Create booking'],
      };
    };

    // what is still missing on a step (the database still has the last word)
    const check = (i) => {
      if (i === 0) return who.check();
      if (i === 1) {
        const s = f.start.value, n = Number(f.qty.value), hit = clash();
        if (!s || s < t0) return { text: 'Choose the day, today or later.', el: f.start };
        if (spans && f.end.value && f.end.value < s) return { text: 'The last day cannot be before the first.', el: f.end };
        if (asksQty && (!Number.isInteger(n) || n < 1 || n > MAX_QTY)) return { text: `${U.ask}? Enter a whole number from 1.`, el: f.qty };
        if (timed && f.st.value && f.et.value && endDay() === s && f.et.value <= f.st.value) return { text: 'The end time must be after the start time.', el: f.et };
        if ((Date.parse(endDay()) - Date.parse(s)) / 86400000 > 366) return { text: 'A booking can last at most a year.', el: asksQty ? f.qty : f.end };
        return hit ? { text: taken(hit) + ' Choose another day.', el: f.start } : null;
      }
      if (custom && f.amount.value !== '' && !(Number(f.amount.value) >= 0)) return { text: 'Check the agreed amount.', el: f.amount };
      const c = money.check();
      if (c) return c;
      return money.paid() > amount() ? { text: `The amount paid cannot be more than ${FD.naira(amount())}.` } : null;
    };

    const create = async (saved) => {
      let r;
      try {
        r = await A.manage.serviceCreate({ service: svc.id, name: who.name.value, phone: who.phone.value, start: f.start.value, end: endDay(), startTime: timed ? f.st.value : '', endTime: timed ? f.et.value : '',
          qty: qty(), amount: amount(), paid: money.paid(), method: money.method(), source: money.source(), notes: f.notes.value });
      } catch (x) {
        if (x.reason === 'taken') { await A.refresh(); render(); }       // someone else took the day while the form was open
        throw x;
      }
      saved();
      const ready = A.refresh();
      say(`Booked ${r.customer} for ${r.service}, reference ${r.ref}.`);
      showDone('Congratulations!', r.customer, ` has been booked for ${r.service}.`, ready,
        () => { const b = (FD.svcBookings || []).find((x) => x.id === r.id); return b ? { make: () => serviceSlipNode(b), about: SERVICE_SLIP } : null; });
    };

    const leave = () => ({ name: who.name.value, phone: who.phone.value, guest: who.guest });
    const panels = [
      h('section', { class: 'nb-step' }, stepHeading('Who is it for?'), kindChips('svc:' + svc.id, leave), who.els),
      h('section', { class: 'nb-step', hidden: true }, stepHeading(!asksQty ? 'When is it?' : V.quantityMakesEnd(svc.unit) ? 'When, and for how long?' : 'When, and how many?'),
        h('p', { class: 'nb-label', text: `${svc.name} · ${FD.naira(svc.price)} ${U.per}` }), dates, times, avail, booked, field('Notes (optional)', f.notes, timed ? 'For example the type of event.' : null)),
      h('section', { class: 'nb-step', hidden: true }, stepHeading('Payment'), total, agreedBtn, agreedPanel, money.els),
    ];
    frame = stepForm({ names: ['Guest', 'When', 'Payment'], panels, paint, check, create, firstBox: () => (who.guest ? null : who.name), filled: () => who.typed() });
    frame.open();
    render();
    who.carry(carry);
    if (carry) focusKind(frame.form); else who.name.focus();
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
      h('div', { class: 'mact' }, h('button', { class: 'btn line', type: 'button', text: 'Print slip', onclick: () => showSlip(() => serviceSlipNode(b), SERVICE_SLIP, { text: 'Back to the booking', go: () => openSvc(b.id) }) })),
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

    // the days of the stay (sql/065): the check-in day, the check-out day, or both, of THIS room. In a booking of several rooms the choice
    // under them says whether the change is for this room only (the start) or for every room. The price follows the nights; payments stay.
    const canMove = b.status === 'booked' || b.status === 'checked_in';
    const t0 = today();
    const inDay = input({ type: 'date', value: b.in, min: b.in < addDays(t0, -7) ? b.in : addDays(t0, -7), max: b.status === 'checked_in' ? (b.in > t0 ? b.in : t0) : null, 'aria-label': 'New check-in day', disabled: !canMove });
    const outDay = input({ type: 'date', value: b.out, min: b.status === 'checked_in' ? t0 : null, 'aria-label': 'New check-out day', disabled: !canMove });
    const datesHint = h('p', { class: 'mhint', 'aria-live': 'polite' });
    const live = rooms.filter((x) => x.status === 'booked' || x.status === 'checked_in');
    const scope = live.length > 1 && canMove ? select([['one', 'This room only'], ['all', `All ${live.length} rooms of this booking`]]) : null;
    if (scope) scope.setAttribute('aria-label', 'Which rooms these days are for');
    const every = () => !!scope && scope.value === 'all';
    const set = () => (every() ? live : [b]);
    // only a day that was changed is sent. With every room chosen and no day changed, the check-out days of the rooms are lined up with this room's.
    const plan = () => {
      const ci = inDay.value && inDay.value !== b.in ? inDay.value : null;
      let co = outDay.value && outDay.value !== b.out ? outDay.value : null;
      if (every() && !ci && !co && live.some((x) => x.out !== b.out)) co = b.out;
      return { ci, co };
    };
    const nightsOf = (x, p) => nightsTo(p.ci || x.in, p.co || x.out);
    const sums = (p) => set().reduce((s, x) => { const n = nightsOf(x, p), r = x.nights ? x.total / x.nights : 0; return { was: s.was + x.total, now: s.now + r * n, nights: s.nights + n - x.nights, bad: s.bad || n < 1 }; }, { was: 0, now: 0, nights: 0, bad: false });
    const showDates = () => {
      const p = plan(), k = set().length;
      if (!p.ci && !p.co) { datesHint.textContent = ''; return; }
      const s = sums(p);
      if (s.bad) { datesHint.textContent = k > 1 ? 'Check-out must be after check-in, for every room.' : 'Check-out must be after check-in.'; return; }
      datesHint.textContent = (k > 1 ? `${plural(k, 'rooms', 'rooms')}: ${s.nights > 0 ? plural(s.nights, 'night', 'nights') + ' more' : s.nights < 0 ? plural(-s.nights, 'night', 'nights') + ' fewer' : 'same nights'} in all. ` : `${plural(nightsOf(b, p), 'night', 'nights')} in all. `) +
        `The ${k > 1 ? 'rooms come' : 'stay comes'} to ${FD.naira(Math.round(s.now))} (was ${FD.naira(s.was)}).` + (live.length > 1 && k === 1 ? ' The other rooms of this booking do not change.' : '');
    };
    inDay.addEventListener('input', showDates); outDay.addEventListener('input', showDates);
    if (scope) scope.addEventListener('change', showDates);
    const saveDates = h('button', { class: 'btn line', type: 'button', text: 'Save days', disabled: !canMove });
    saveDates.addEventListener('click', () => run(saveDates, err, async () => {
      if (!inDay.value || !outDay.value) { err.textContent = 'Choose both days.'; return; }
      const p = plan(), k = set().length;
      if (!p.ci && !p.co) { err.textContent = 'Change a day first.'; return; }
      const s = sums(p);
      if (s.bad) { err.textContent = k > 1 ? 'Check-out must be after check-in, for every room.' : 'Check-out must be after check-in.'; return; }
      const say1 = [p.ci ? `check-in to ${FD.fmtDay(p.ci)}` : '', p.co ? `check-out to ${FD.fmtDay(p.co)}` : ''].filter(Boolean).join(' and ');
      if (!confirm(k > 1 ? `Change the ${say1} for all ${k} rooms of ${b.guest}?\n\nThe rooms come to ${FD.naira(Math.round(s.now))} (was ${FD.naira(s.was)}). Payments stay as they are. If any room cannot move, none do.`
        : `Change ${b.guest}'s ${b.type} stay from ${FD.fmtDay(b.in)} - ${FD.fmtDay(b.out)} to ${FD.fmtDay(p.ci || b.in)} - ${FD.fmtDay(p.co || b.out)}?\n\nThe stay comes to ${FD.naira(Math.round(s.now))} (was ${FD.naira(s.was)}). Payments stay as they are.${live.length > 1 ? ' The other rooms of this booking do not change.' : ''}`)) return;
      await A.manage.dates(b.id, p.ci, p.co, every());
      await after(k > 1 ? `Days of ${k} rooms changed: ${say1}.` : `Days changed: ${FD.fmtDay(p.ci || b.in)} to ${FD.fmtDay(p.co || b.out)}.`);
    }));

    // room type: move THIS room to another type, an upgrade or a move down (sql/066). The old room number is cleared (it belongs to the old type).
    // The price is the new room's, or the guest keeps what they pay now (a free upgrade: counted as a discount, so the desk's discount limit applies).
    let upgradeBox = null;
    const others = canMove ? (FD.roomTypes || []).filter((r) => r.name !== b.type) : [];
    if (others.length) {
      const typeSel = select([['', 'Choose a room type']].concat(others.map((r) => [r.name, `${r.name}, ${FD.naira(r.rate)} a night`])));
      typeSel.setAttribute('aria-label', 'New room type');
      const priceSel = select([['new', "Charge the new room's price"], ['keep', `Free upgrade: keep ${FD.naira(b.rate)} a night`]]);
      priceSel.setAttribute('aria-label', 'Price of the new room');
      const upHint = h('p', { class: 'mhint', 'aria-live': 'polite' });
      const rateOf = (list) => (priceSel.value === 'keep' && b.rate < list ? b.rate : b.agreedRate != null ? list : Math.round(list * (1 - (b.discount || 0) / 100)));
      const upText = () => {
        const t = others.find((r) => r.name === typeSel.value);
        if (!t) return '';
        const rate = rateOf(t.rate), total = money0(rate * b.nights), paid = b.paid || 0;
        return `${t.name}: ${FD.naira(rate)} a night × ${plural(b.nights, 'night', 'nights')} = ${FD.naira(total)} (was ${FD.naira(b.total)}). ` +
          (paid > total ? `They have paid ${FD.naira(money0(paid - total))} more than that. ` : paid === total ? 'Paid in full. ' : `Balance ${FD.naira(money0(total - paid))}. `) +
          (priceSel.value === 'keep' && b.rate >= t.rate ? 'This room is not dearer, so its own price applies. ' : '') +
          (b.status === 'checked_in' && b.in < today() && priceSel.value === 'new' ? 'The new price counts for every night of the stay, including the nights already spent. ' : '') +
          'The room number is cleared: set the new one under Room number.';
      };
      const showUp = () => { upHint.textContent = upText(); };
      typeSel.addEventListener('change', showUp); priceSel.addEventListener('change', showUp);
      const move = h('button', { class: 'btn line', type: 'button', text: 'Move to this room type' });
      move.addEventListener('click', () => run(move, err, async () => {
        if (!typeSel.value) { err.textContent = 'Choose the room type to move to.'; return; }
        if (!confirm(`Move ${b.guest} from ${b.type} to ${typeSel.value}?\n\n${upText()}\n\nPayments stay as they are.`)) return;
        await A.manage.roomType(b.id, typeSel.value, priceSel.value === 'keep');
        await after(`Moved to ${typeSel.value}. Set the new room number below.`);
      }));
      upgradeBox = h('div', { class: 'msec' }, h('h3', { text: 'Upgrade or change the room type' }),
        h('div', { class: 'mgrid' }, field('Move to', typeSel), field('Price', priceSel)), upHint, h('div', { class: 'mact' }, move));
    }

    // room number
    const room = input({ type: 'text', maxlength: 20, autocomplete: 'off', value: b.roomNo, 'aria-label': 'Room number', placeholder: 'Room number' });
    const saveRoom = h('button', { class: 'btn line', type: 'button', text: 'Save room', disabled: b.status === 'checked_out' });
    const mine = b.roomNo ? [b.roomNo] : [];
    const picker = b.status !== 'checked_out' && numbersOf(b.type).length ? roomTiles({ picked: mine, get: () => ({ type: b.type, ci: b.in, co: b.out, max: 1, exceptId: b.id }) }) : null;
    if (picker) picker.paint();
    saveRoom.addEventListener('click', () => run(saveRoom, err, async () => { const no = (picker ? mine[0] || '' : room.value).trim(); await A.manage.room(b.id, no); await after(no ? `Room ${no} saved.` : 'Room number cleared.'); }));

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
      const pair = discountPair(() => b.listRate, () => { err.textContent = ''; showCalc(); }, b.agreedRate != null ? 'price' : 'percent', b.agreedRate != null ? b.agreedRate : b.discount ? pct(b.discount) : '', () => b.nights);
      const showCalc = () => {
        const d = ST.discounted(b.listRate, pair.mode(), pair.value()), total = money0(Math.round(d.rate * b.nights * 100) / 100), paid = b.paid || 0;
        if (!b.listRate || !b.nights) { dprice.textContent = ''; return; }
        if (!d.ok) { dprice.textContent = pair.typed() === 'total' ? `The total must be from 0 to ${FD.naira(money0(b.listRate * b.nights))} (${plural(b.nights, 'night', 'nights')} at ${FD.naira(b.listRate)}).` : `The price must be from 0 to ${FD.naira(b.listRate)} a night.`; return; }
        const fine = Math.round(d.rate * 100) / 100 !== d.rate;     // a total that does not divide into whole kobo a night (sql/067)
        let t = fine ? `${plural(b.nights, 'night', 'nights')} = ${FD.naira(total)}, about ${FD.naira(Math.round(d.rate * 100) / 100)} a night. It adds up exactly.` : `${plural(b.nights, 'night', 'nights')} × ${FD.naira(d.rate)} = ${FD.naira(total)}.`;
        if (d.rate < b.listRate) t += ` ${pct(d.percent)}% off ${FD.naira(b.listRate)} a night, ${FD.naira(money0(b.listRate * b.nights - total))} less.`;
        if (paid > 0) t += paid > total ? ` They are paying ${FD.naira(money0(paid - total))} more than the total.` : paid === total ? ' Paid in full.' : ` Balance ${FD.naira(money0(total - paid))}.`;
        dprice.textContent = t;
      };
      showCalc();
      const apply = h('button', { class: 'btn line', type: 'button', text: cheaper ? 'Update discount' : 'Apply discount' });
      apply.addEventListener('click', () => run(apply, err, async () => {
        const v = pair.value(), byPrice = pair.mode() === 'price' && v !== '';
        const r = await A.manage.discount(b.id, byPrice ? 0 : Number(v) || 0, dwhy.value, byPrice ? Number(v) : null);
        await after(Number(r.net_rate) < b.listRate ? `${FD.naira(Math.round(Number(r.net_rate) * b.nights * 100) / 100)} agreed for ${plural(b.nights, 'night', 'nights')}: about ${FD.naira(Math.round(Number(r.net_rate) * 100) / 100)} a night (${pct(r.discount_percent)}% off).` : 'Discount removed.');
      }));
      discountBox = h('div', { class: 'msec' }, h('h3', { text: many ? 'Discount (this room)' : 'Discount' }),
        cheaper ? h('p', { class: 'mhint', text: `${pct(b.discount)}% off, given by ${b.discountBy || 'staff'}${b.discountReason ? ': ' + b.discountReason : ''}.` }) : null,
        h('div', { class: 'mgrid three' }, field(many ? 'Agreed total, this room (₦)' : 'Agreed total (₦)', pair.total), field('Agreed price a night (₦)', pair.price), field('Discount (%)', pair.percent)),
        field('Reason', dwhy), dprice, h('div', { class: 'mact' }, apply));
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
      h('div', { class: 'msec' }, h('h3', { text: 'Check-in and check-out days' }), canMove ? null : h('p', { class: 'mhint', text: 'This stay is finished, so its dates cannot change.' }),
        h('div', { class: 'mgrid' }, field('Check-in day', inDay), field('Check-out day', outDay)),
        scope ? field('Change these days for', scope) : null, datesHint, h('div', { class: 'mact' }, saveDates)),
      upgradeBox,
      together,
      discountBox,
      h('div', { class: 'msec' }, h('h3', { text: 'Room number' }), picker ? [picker.el, h('div', { class: 'mact' }, saveRoom)] : h('div', { class: 'mact' }, room, saveRoom)),
      h('div', { class: 'msec' }, h('h3', { text: 'Payments' }),
        web && web.text ? h('p', { class: 'sd-note ' + (web.confirmed ? 'info' : 'warn') }, web.text,
          web.proof && !web.confirmed ? h('a', { href: web.proof, target: '_blank', rel: 'noopener noreferrer', text: ' Open the receipt (' + web.proof.split('/')[2] + ')' }) : null) : null,
        ...(payList.length ? payList : [h('p', { class: 'mhint', text: 'No payments recorded yet.' })]),
        h('div', { class: 'mgrid' }, amount, method), payFor, pnote, h('div', { class: 'mact' }, addPay), h('p', { class: 'mhint', text: 'Use a minus sign for a refund. Recorded by mistake? Press Undo beside it.' })),
      err);
  };

  /* ---------- the guest slip: 80 mm (or 58 mm) receipt paper, with a signature place for check-in and for check-out ---------- */
  const row = (k, v, cls) => h('div', { class: 'slip-row ' + (cls || '') }, h('span', { text: k }), h('span', { text: v }));
  const rule = () => h('hr', { class: 'slip-rule' });
  const slipHead = () => {
    const facts = window.FD_FACTS || {}, hotel = (A.hotel && A.hotel()) || {};
    return h('div', { class: 'slip-head' }, h('b', { text: facts.HOTEL_NAME || hotel.name || 'Hotel' }),
      facts.HOTEL_ADDRESS ? h('span', { text: facts.HOTEL_ADDRESS }) : null, facts.HOTEL_PHONE ? h('span', { text: 'Tel ' + facts.HOTEL_PHONE }) : null);
  };
  const slipSign = (label) => h('div', { class: 'slip-sign' }, h('b', { text: label }), h('div', { class: 'slip-line', text: 'Guest signature' }),
    h('div', { class: 'slip-meta' }, h('span', { text: 'Date and time:' }), h('span', { class: 'slip-fill' })), h('div', { class: 'slip-meta' }, h('span', { text: 'Staff:' }), h('span', { class: 'slip-fill' })));
  const slipFoot = (...lines) => {
    const hotel = (A.hotel && A.hotel()) || {}, me = (A.me && (A.me.name || A.me.email)) || '';
    return h('div', { class: 'slip-foot' }, lines.filter(Boolean).map((t) => h('span', { text: t })),
      h('span', { text: `Printed ${new Date().toLocaleString('en-GB', { day: 'numeric', month: 'short', year: 'numeric', hour: 'numeric', minute: '2-digit', hourCycle: 'h12', timeZone: hotel.timezone || 'Africa/Lagos' }).replace(/\b[ap]m\b/, (x) => x.toUpperCase())}${me ? ' by ' + me : ''}` }),
      h('span', { text: 'Thank you for staying with us.' }));
  };
  const slipNode = (b) => {
    const facts = window.FD_FACTS || {};
    const rooms = ST.group(b, FD.bookings), many = rooms.length > 1, all = ST.money(rooms), owed = all.balance;
    const shared = ST.slipShared(rooms), lines = ST.slipLines(rooms);
    return h('div', { class: 'slip' },
      slipHead(),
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
      slipSign('CHECK-IN'), rule(), slipSign('CHECK-OUT'), rule(),
      slipFoot(facts.CHECKIN_TIME ? 'Check-in from ' + facts.CHECKIN_TIME : '', facts.CHECKOUT_TIME ? 'Checkout by ' + facts.CHECKOUT_TIME : '', b.bookedBy ? 'Booked by ' + b.bookedBy : ''));
  };
  // the same slip for a hall, pool or gym booking: what was booked, when, and what is owed
  const serviceSlipNode = (b) => {
    const day = (d) => FD.fmtDay(d) + ' ' + d.slice(0, 4), owed = V.owed(b);
    return h('div', { class: 'slip' },
      slipHead(),
      rule(), row('BOOKING SLIP', 'Ref ' + b.ref, 'strong'), rule(),
      row('Guest', b.name), b.phone ? row('Phone', b.phone) : null, row('Service', b.service),
      b.start === b.end ? row('Date', day(b.start)) : [row('From', day(b.start)), row('To', day(b.end))],
      b.startTime ? row('Time', b.startTime.slice(0, 5) + (b.endTime ? ' to ' + b.endTime.slice(0, 5) : '')) : null,
      V.asksQuantity(b.unit) ? row('How many', V.countWord(b.unit, b.qty)) : null, rule(),
      row('TOTAL', FD.naira(b.amount), 'strong'), row('Paid', FD.naira(b.paid)),
      row(owed > 0 ? 'BALANCE' : 'PAID IN FULL', owed > 0 ? FD.naira(owed) : '✓', 'strong'), rule(),
      slipSign('GUEST'), rule(), slipFoot());
  };

  const slipWidth = () => { try { return localStorage.getItem('alejo_slip_width') || '80'; } catch (e) { return '80'; } };   // private mode
  // print only the slip: a copy is put at the end of the page for the print, and the paper size is set for the chosen width
  const printSlip = (node, width) => {
    const old = document.getElementById('slipPrint'); if (old) old.remove();
    const page = document.getElementById('slipPage') || document.head.appendChild(h('style', { id: 'slipPage' }));
    page.textContent = `@page { size: ${width}mm auto; margin: 2mm; }`;
    const copy = h('div', { id: 'slipPrint', class: 'slip-w' + width }, node);
    document.body.append(copy);
    const after = () => { copy.remove(); window.removeEventListener('afterprint', after); };
    window.addEventListener('afterprint', after);
    window.print();
  };

  /* ---------- what the desk sees once a booking is saved: who, that it worked, and the slip. Nothing else; the booking stays in the list. ---------- */
  const showDone = (heading, name, rest, ready, slip) => {
    const err = h('p', { class: 'ok-err', role: 'alert' });
    const print = h('button', { class: 'btn ok-print', type: 'button', text: 'Print slip', 'aria-describedby': 'okLine' });
    print.addEventListener('click', () => {
      const found = slip();
      err.textContent = found ? '' : 'The slip could not be loaded. Close this, then open the booking from the list to print it.';
      if (found) showSlip(found.make, found.about);
    });
    // the tick draws itself, a ring and a few sparks leave it once, then the words and the button rise (app.css; all still with reduced motion)
    const badge = h('div', { class: 'ok-badge', 'aria-hidden': 'true' }, h('span', { class: 'ok-ring' }),
      Array.from({ length: 12 }, (_, i) => h('i', { style: `--a:${i * 30}deg` })), h('span', { class: 'ok-disc' }));
    badge.lastChild.innerHTML = '<svg viewBox="0 0 48 48" width="56" height="56" fill="none"><path d="M10 25.5 19.5 35 38 15" pathLength="1" stroke="currentColor" stroke-width="5.5" stroke-linecap="round" stroke-linejoin="round"/></svg>';
    show('Booking saved', h('div', { class: 'ok-done' },
      h('div', { class: 'ok-mid' }, badge, h('h3', { class: 'ok-h', text: heading }), h('p', { class: 'ok-line', id: 'okLine' }, h('b', { text: name }), rest)),
      err, print));
    dlg.classList.add('ok');
    // the button needs the new booking in hand: it waits for the refresh, normally a moment
    busy(print, true); print.textContent = 'Preparing slip…';
    Promise.resolve(ready).catch(() => {}).then(() => { busy(print, false); print.textContent = 'Print slip'; if (print.isConnected) print.focus(); });
  };

  // the slip as it will come out of the printer, with the paper width and the Print button. back: where the second button leads, if anywhere.
  const showSlip = (make, about, back) => {
    let width = slipWidth();
    const wsel = select([['80', 'Paper 80 mm (usual receipt roll)'], ['58', 'Paper 58 mm (narrow roll)']]); wsel.value = width; wsel.setAttribute('aria-label', 'Paper width');
    const holder = h('div', { class: 'slip-preview slip-w' + width }, make());
    wsel.addEventListener('change', () => { width = wsel.value; holder.className = 'slip-preview slip-w' + width; try { localStorage.setItem('alejo_slip_width', width); } catch (e) { /* private mode */ } });
    const printIt = h('button', { class: 'btn', type: 'button', text: 'Print slip' });
    printIt.addEventListener('click', () => printSlip(make(), width));
    show('Guest slip', h('p', { class: 'mhint', text: about }),
      h('div', { class: 'mgrid' }, field('Paper', wsel), h('span')), holder,
      h('div', { class: 'mact' }, printIt, back ? h('button', { class: 'btn line', type: 'button', text: back.text, onclick: back.go }) : null));
    printIt.focus({ preventScroll: true });
  };
  const STAY_SLIP = 'A small slip for the guest: their stay and what they owe, with a place to sign when they arrive and when they leave.';
  const SERVICE_SLIP = 'A small slip for the guest: what they booked and what they owe, with a place to sign.';
  const openSlip = (b) => showSlip(() => slipNode(b), STAY_SLIP, { text: 'Back to the stay', go: () => openStay(b.id) });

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

  // every room number and who has it tonight; a taken one opens that stay
  const openRooms = () => {
    const ci = today(), co = addDays(ci, 1);
    const groups = FD.roomTypes.filter((r) => (r.numbers || []).length).map((r) => {
      const list = ST.roomState(r.numbers, FD.bookings, ci, co);
      const loose = FD.bookings.filter((b) => b.type === r.name && !b.roomNo && (b.status === 'booked' || b.status === 'checked_in') && b.in < co && b.out > ci).length;
      const free = list.filter((x) => !x.taken).length;
      return { r, list, loose, free };
    });
    const sum = (k) => groups.reduce((s, g) => s + g[k], 0), all = groups.reduce((s, g) => s + g.list.length, 0), loose = sum('loose');
    show('Rooms tonight',
      h('p', { class: 'mhint', text: `${sum('free')} of ${all} room numbers are free.` + (loose ? ` ${loose} ${loose === 1 ? 'stay has' : 'stays have'} no room number yet.` : '') }),
      ...groups.map((g) => h('div', { class: 'rp' },
        h('div', { class: 'rp-h' }, h('b', { text: g.r.name }), h('small', { class: 'rp-count', text: `${g.free} of ${g.list.length} free` + (g.loose ? ` · ${g.loose} without a number` : '') })),
        h('div', { class: 'rp-grid' }, g.list.map((x) => {
          const word = x.taken ? first(x.guest) + (x.status === 'booked' ? ' (due)' : '') : x.leaving ? 'Leaving' : 'Free';
          return h('button', { class: 'rp-no' + (x.taken ? ' busy' : ''), type: 'button', disabled: !x.id, 'aria-label': `Room ${x.no}, ${x.taken ? (x.status === 'booked' ? 'due: ' : 'taken by ') + x.guest : word.toLowerCase()}`,
            onclick: () => openStay(x.id) }, h('b', { text: x.no }), h('small', { text: word }));
        })))));
  };
  const roomsBtn = $('#brooms');
  if (roomsBtn) { roomsBtn.hidden = !FD.roomTypes.some((r) => (r.numbers || []).length); roomsBtn.addEventListener('click', openRooms); }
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
