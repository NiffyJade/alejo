/* Bookings page: the guests who filled in the desk form (website/desk.html, sql/063) and are waiting to pay.
   "Take payment" saves the booking and checks them in; the "Desk form" button shows the QR code to print. */
(async () => {
  'use strict';
  if (!document.body || document.body.dataset.page !== 'bookings') return;
  if (window.AlejoReady) await window.AlejoReady;
  const A = window.Alejo, FD = window.FD;
  if (!A || !A.live || !A.manage || !A.manage.desk) return;

  const $ = (s) => document.querySelector(s);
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
  const plural = (n, one) => `${n} ${one}${n === 1 ? '' : 's'}`;
  const say = (t) => { const s = $('#mstatus'); if (!s) return; s.textContent = ''; setTimeout(() => { s.textContent = t; }, 40); };
  const PAY = { cash: 'cash', transfer: 'bank transfer', pos: 'card (POS)' };
  const dlg = $('#mdlg'), body = $('#mbody'), title = $('#mdt');
  const show = (t, ...nodes) => { title.textContent = t; body.replaceChildren(...nodes.filter(Boolean)); if (!dlg.open) dlg.showModal(); };
  const addDays = (d, n) => new Date(Date.parse(d + 'T00:00:00Z') + n * 86400000).toISOString().slice(0, 10);
  const between = (a, b) => Math.round((Date.parse(b + 'T00:00:00Z') - Date.parse(a + 'T00:00:00Z')) / 86400000);
  const isDay = (d) => /^\d{4}-\d{2}-\d{2}$/.test(d || '') && !isNaN(Date.parse(d + 'T00:00:00Z'));
  const total = (g) => g.rooms.reduce((s, r) => s + (Number(r.rate) || 0) * r.qty * g.nights, 0);

  const box = $('#deskQ'), list = $('#deskList'), button = $('#bdesk');
  let data = null, drawn = '';

  const draw = () => {
    const waiting = data.waiting;
    box.hidden = !waiting.length && !data.on;
    $('#deskCount').textContent = waiting.length ? String(waiting.length) : '';
    $('#deskEmpty').hidden = !!waiting.length;
    const key = JSON.stringify(waiting);
    if (key === drawn) return;                                     // leave the cards alone (and the keyboard focus) when nothing changed
    drawn = key;
    list.replaceChildren(...waiting.map((g) => {
      const full = g.rooms.filter((r) => r.free < r.qty);
      return h('li', { class: 'desk-card' },
        h('span', { class: 'desk-no', text: g.no, 'aria-label': 'Number ' + g.no }),
        h('div', { class: 'desk-who' },
          h('b', { text: g.name }),
          h('small', {}, h('a', { href: 'tel:' + g.phone.replace(/[^\d+]/g, ''), text: g.phone }), ` · ${g.minutes < 1 ? 'just now' : 'waiting ' + g.minutes + ' min'}`),
          h('small', { text: `${g.rooms.map((r) => `${r.qty} × ${r.type}`).join(', ')} · ${FD.fmtDay(g.check_in)} to ${FD.fmtDay(g.check_out)} (${plural(g.nights, 'night')})${total(g) ? ' · ' + FD.naira(total(g)) : ''}${g.pay_with ? ' · will pay by ' + PAY[g.pay_with] : ''}` }),
          g.check_in > data.today ? h('small', { class: 'desk-warn', text: `Arrives later, on ${FD.fmtDay(g.check_in)}. Nothing is held until you book it.` }) : null,
          g.note ? h('small', { class: 'desk-note', text: '“' + g.note + '”' }) : null,
          g.known && g.known.toLowerCase() !== g.name.toLowerCase() ? h('small', { class: 'desk-warn', text: `This number is on file as ${g.known}: the booking will be under that name.` }) : null,
          full.length ? h('small', { class: 'desk-warn', text: `${full.map((r) => r.type).join(', ')} is now full. Choose another room when taking payment.` }) : null),
        h('div', { class: 'desk-do' },
          h('button', { class: 'btn small', type: 'button', text: 'Take payment', 'aria-label': 'Take payment from ' + g.name, onclick: () => take(g) }),
          h('button', { class: 'mlink', type: 'button', text: 'Remove', 'aria-label': 'Remove ' + g.name, onclick: () => remove(g) })));
    }));
  };

  let loading = false;
  const refresh = async () => {
    if (loading) return;
    loading = true;
    try { data = await A.manage.desk.list(); button.hidden = false; draw(); }
    catch (e) { /* offline, or sql/063 not applied: try again on the next round */ }
    finally { loading = false; }
  };

  const remove = async (g) => {
    if (!window.confirm(`Remove ${g.name} from the waiting list? Nothing has been booked.`)) return;
    try { await A.manage.desk.remove(g.id); say(`Removed ${g.name}.`); } catch (e) { say(e.message); }
    drawn = ''; refresh();
  };

  /* ---------- take the money and check in ---------- */
  const take = (g) => {
    const types = FD.roomTypes || [];
    const rateOf = (name) => { const t = types.find((x) => x.name === name); return t ? Number(t.rate) || 0 : 0; };
    const field = (label, control) => h('label', { class: 'mfield' }, h('span', { text: label }), control);
    const input = (attrs) => h('input', Object.assign({ class: 'minput' }, attrs));
    const today = data.today || FD.NOW.date;
    const inDay = input({ type: 'date', min: today, value: g.check_in < today ? today : g.check_in });
    const outDay = input({ type: 'date', value: g.check_in < today ? addDays(today, g.nights) : g.check_out });
    let len = g.nights;                                           // the last stay length that made sense
    const nightsN = () => (isDay(inDay.value) && isDay(outDay.value) ? between(inDay.value, outDay.value) : 0);
    const lines = g.rooms.map((r) => {
      const line = {
        type: h('select', { class: 'minput' }, types.map((t) => h('option', { value: t.name, text: t.name + (t.rate ? ' · ' + FD.naira(t.rate) : ''), selected: t.name === r.type }))),
        qty: input({ type: 'number', min: '1', max: '30', inputmode: 'numeric', value: r.qty }),
      };
      // the same three boxes as New booking: agreed total, price a night, percent off (manage.js). Out of sight until asked for.
      const d = window.AlejoPriceBoxes(() => rateOf(line.type.value), () => { typed = false; update(); }, undefined, undefined, () => nightsN(), () => Number(line.qty.value) || 1);
      const open = (on) => { panel.hidden = !on; button.hidden = on; if (on) d.price.focus(); else { d.set('percent', ''); typed = false; update(); } };
      const button = h('button', { class: 'mlink', type: 'button', text: 'Discount or agreed price', 'aria-label': 'Discount or agreed price for ' + r.type, onclick: () => open(true) });
      const panel = h('div', { class: 'mpanel', hidden: true },
        h('div', { class: 'mgrid three' }, field('Agreed total (₦)', d.total), field('Agreed price a night (₦)', d.price), field('Discount (%)', d.percent)),
        h('button', { class: 'mlink', type: 'button', text: 'Use the normal price', onclick: () => open(false) }));
      // room numbers as tiles, for the types that have them; rebuilt when another type is chosen
      const nos = { el: h('div', {}), type: null, tiles: null, picked: [] };
      nos.paint = () => {
        const type = line.type.value;
        if (nos.type !== type) {
          nos.type = type; nos.picked.length = 0;
          nos.tiles = window.AlejoHasNumbers(type) ? window.AlejoRoomTiles({ picked: nos.picked, onChange: () => update(), get: () => ({ type, ci: inDay.value, co: outDay.value, max: Number(line.qty.value) || 0,
            others: new Set(lines.filter((l) => l !== line && l.type.value === type).flatMap((l) => l.nos.picked)) }) }) : null;
          nos.el.replaceChildren(...(nos.tiles ? [nos.tiles.el] : []));
        }
        if (nos.tiles) nos.tiles.paint();
      };
      return Object.assign(line, { d, button, panel, nos });
    });
    const reason = input({ type: 'text', maxlength: '200', autocomplete: 'off' });
    const reasonField = field('Reason for the discount (optional)', reason);
    const paid = input({ type: 'number', min: '0', step: 'any', inputmode: 'decimal' });
    const method = h('select', { class: 'minput' }, [['', 'How was it paid?'], ['cash', 'Cash'], ['transfer', 'Bank transfer'], ['pos', 'POS / card'], ['other', 'Other']].map(([v, t]) => h('option', { value: v, text: t, selected: v === (g.pay_with || '') })));
    const room = input({ type: 'text', maxlength: '20', autocomplete: 'off' });
    const roomField = field('Room number (optional)', room);
    const now = h('input', { type: 'checkbox', checked: true });
    const stayNote = h('p', { class: 'desk-sum', 'aria-live': 'polite' });
    const sum = h('p', { class: 'desk-sum', 'aria-live': 'polite' }), err = h('p', { class: 'desk-warn', role: 'alert' });
    const go = h('button', { class: 'btn', type: 'submit', text: 'Save and check in' });
    const count = () => lines.reduce((s, l) => s + (Number(l.qty.value) || 0), 0);
    const quoteNow = () => window.AlejoStay.quote(lines.map((l) => ({ type: l.type.value, qty: l.qty.value, mode: l.d.mode(), value: l.d.value(), bump: l.d.bump(), bumpRate: l.d.bumpRate() })), types, nightsN(), inDay.value);
    const badPrice = (q) => {
      const i = q.rows.findIndex((r) => !r.ok);
      if (i < 0) return '';
      const r = q.rows[i];
      return lines[i].d.typed() === 'total' ? `${r.type}: the total must be from 0 to ${FD.naira(r.list * r.qty * r.nights)}.` : `${r.type}: the price must be from 0 to ${FD.naira(r.list)} a night.`;
    };
    let typed = false, wasLater = false;
    const update = () => {
      lines.forEach((l) => { l.d.mirror(); l.nos.paint(); });                          // the other boxes follow the room, the number of rooms and the nights
      const q = quoteNow(), t = q.total, bad = badPrice(q);
      const full = q.rows.reduce((s, r) => s + r.list * r.qty * Math.max(0, nightsN()), 0), off = Math.round((full - t) * 100) / 100;
      if (!typed) paid.value = t && !bad ? String(t) : '';
      const p = Number(paid.value) || 0;
      sum.textContent = bad || (full > 0 ? `Total ${FD.naira(t)}${off > 0 ? ` (${FD.naira(off)} off)` : ''}. ${p >= t ? (p > t ? `${FD.naira(p - t)} more than the total.` : 'Paid in full.') : `Balance ${FD.naira(Math.round((t - p) * 100) / 100)}.`}` : '');
      reasonField.hidden = !(off > 0) || !!bad;
      roomField.hidden = count() !== 1 || lines.some((l) => l.nos.tiles);
      if (nightsN() > 0) len = nightsN();
      const later = isDay(inDay.value) && inDay.value > today;      // arriving later is booked, not checked in
      if (later) now.checked = false; else if (wasLater) now.checked = true;      // back to today: ticked again
      wasLater = later; now.disabled = later;
      stayNote.textContent = nightsN() > 0 ? `${plural(nightsN(), 'night')}${later ? ', arriving later: it will be booked, not checked in' : ''}.` : 'Check out must be after check in.';
      go.textContent = now.checked ? 'Save and check in' : 'Save booking';
    };
    paid.addEventListener('input', () => { typed = true; update(); });
    inDay.addEventListener('change', () => {                      // check out follows check in, so the stay keeps its length
      const keep = len;
      if (!isDay(inDay.value) || inDay.value < today) inDay.value = today;
      outDay.value = addDays(inDay.value, keep); typed = false; update();
    });
    outDay.addEventListener('change', () => { if (isDay(inDay.value) && (!isDay(outDay.value) || outDay.value <= inDay.value)) outDay.value = addDays(inDay.value, 1); typed = false; update(); });
    [now, ...lines.flatMap((l) => [l.type, l.qty])].forEach((el) => el.addEventListener(el.tagName === 'SELECT' || el.type === 'checkbox' ? 'change' : 'input', update));

    const form = h('form', { class: 'msec desk-form', onsubmit: async (e) => {
      e.preventDefault();
      err.textContent = '';
      if (nightsN() < 1 || nightsN() > 90) { err.textContent = 'Check out must be after check in.'; return; }
      if (Number(paid.value) > 0 && !method.value) { err.textContent = 'Choose how it was paid.'; method.focus(); return; }
      const bad = badPrice(quoteNow());
      if (bad) { err.textContent = bad; return; }
      const rooms = lines.flatMap((l) => {
        const v = l.d.value(), bump = l.d.bump(), o = { type: l.type.value, qty: (Number(l.qty.value) || 0) - bump };
        if (v !== '') o[l.d.mode() === 'price' ? 'price' : 'discount'] = Number(v);
        // an agreed total that does not split evenly: some rooms of the line pay one kobo more for the stay
        const parts = bump > 0 ? [o, Object.assign({}, o, { qty: bump, price: l.d.bumpRate() })].filter((x) => x.qty > 0) : [o];
        let used = 0;                                              // the chosen numbers are dealt out over the parts, one a room
        return parts.map((p) => { const mine = l.nos.picked.slice(used, used + p.qty); used += p.qty; return mine.length ? Object.assign({}, p, { numbers: mine }) : p; });
      });
      const chosen = lines.flatMap((l) => l.nos.picked);
      go.disabled = true;
      try {
        await A.manage.desk.checkIn({ id: g.id, rooms, nights: nightsN(), checkIn: inDay.value, discountReason: reason.value.trim(),
          paid: Number(paid.value) || 0, method: method.value, room: count() === 1 ? (lines.some((l) => l.nos.tiles) ? chosen[0] || '' : room.value.trim()) : '', checkInNow: now.checked });
        dlg.close();
        say(`${g.name} is ${now.checked ? 'checked in' : 'booked'}.`);
        drawn = ''; refresh();
        await A.refresh();
      } catch (x) {
        err.textContent = x.message;
        go.disabled = false;
        if (x.reason === 'room_taken') { await A.refresh(); update(); }
        if (x.reason === 'desk_gone') { drawn = ''; refresh(); }
      }
    } },
      h('p', {}, h('b', { text: g.name }), ` · ${g.phone} · number ${g.no}`),
      lines.map((l) => [h('div', { class: 'mgrid' }, field('Room type', l.type), field('How many', l.qty)), l.nos.el, h('div', { class: 'mroom-opts' }, l.button), l.panel]),
      h('div', { class: 'mgrid' }, field('Check in', inDay), field('Check out', outDay)),
      stayNote,
      sum,
      reasonField,
      h('div', { class: 'mgrid' }, field('Amount paid now (₦)', paid), field('How was it paid?', method)),
      roomField,
      h('label', { class: 'desk-tick' }, now, ' Check them in now'),
      err, go);
    update();
    show('Take payment', form);
  };

  /* ---------- the QR code and the switch ---------- */
  const link = () => location.origin + '/desk.html?h=' + encodeURIComponent(data.slug);
  const qr = () => {
    const code = window.qrcode(0, 'M'); code.addData(link()); code.make();
    const el = h('div', { class: 'desk-qr', role: 'img', 'aria-label': 'QR code for the check-in form' });
    el.innerHTML = code.createSvgTag({ cellSize: 6, margin: 12, scalable: true });    // the library's own drawing of the link above
    return el;
  };
  const print = () => {
    const name = (A.hotel && A.hotel() && A.hotel().name) || '';
    const sign = h('div', { id: 'deskSign' }, h('h1', { text: name }), h('h2', { text: 'Check in here' }), qr(),
      h('p', { text: 'Point your phone camera at the code, fill in your details, then come to the desk to pay.' }), h('small', { text: link() }));
    unsign();
    document.body.append(sign);                        // shown only on paper; kept until the window closes, as phones print after print() returns
    document.body.classList.add('print-sign');
    window.print();
  };
  const unsign = () => { document.body.classList.remove('print-sign'); const old = $('#deskSign'); if (old) old.remove(); };
  dlg.addEventListener('close', unsign);
  const setOn = async (on) => {
    try { await A.manage.desk.switch(on); await refresh(); say(on ? 'The desk form is on.' : 'The desk form is off.'); openForm(); }
    catch (e) { say(e.message); }
  };
  const openForm = () => {
    if (!data.on) {
      show('Desk check-in form', h('div', { class: 'msec' },
        h('p', { text: 'For busy times: guests scan a QR code and type their own details. They appear at the top of this page, and you take the payment and check them in. Nothing is booked until you do.' }),
        data.can_switch ? h('button', { class: 'btn', type: 'button', text: 'Switch the form on', onclick: () => setOn(true) }) : h('p', { class: 'desk-warn', text: 'The form is off. Ask a manager or the owner to switch it on.' })));
      return;
    }
    const copy = h('button', { class: 'btn line', type: 'button', text: 'Copy link', onclick: async () => {
      try { await navigator.clipboard.writeText(link()); copy.textContent = 'Copied'; } catch (e) { copy.textContent = 'Copy it from above'; }
    } });
    show('Desk check-in form', h('div', { class: 'msec' },
      h('p', { text: 'Print this code and put it at the front desk.' }), qr(), h('p', { class: 'desk-link', text: link() }),
      h('div', { class: 'desk-btns' },
        h('button', { class: 'btn', type: 'button', text: 'Print the sign', onclick: print }), copy,
        h('a', { class: 'btn line', href: link() + '&tablet=1', target: '_blank', rel: 'noopener', text: 'Open on this tablet' })),
      data.can_switch ? h('button', { class: 'mlink', type: 'button', text: 'Switch the form off', onclick: () => setOn(false) }) : null));
  };
  button.addEventListener('click', openForm);

  await refresh();
  setInterval(() => { if (!document.hidden) refresh(); }, 8000);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
})();
