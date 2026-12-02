/* Alejo dashboard: Guests. Search a returning guest by name or phone, open their profile (stays, what they spent, notes, a usual
   discount) and book them again. Signed in only: the list comes from staff_find_guests and staff_guest_profile (sql/037), which only
   answer staff of the hotel. "Book again" opens New booking on the Bookings page with the guest filled in (bookings.html?book=ID). */
(async () => {
  'use strict';
  if (!document.body || document.body.dataset.page !== 'guests') return;
  const release = window.AlejoBoot ? window.AlejoBoot.hold() : () => {};
  if (window.AlejoReady) await window.AlejoReady;
  const A = window.Alejo, FD = window.FD, LIVE = !!(A && A.live);

  const $ = (s, r = document) => r.querySelector(s);
  const h = (tag, attrs, ...kids) => {
    const el = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs || {})) {
      if (v === false || v == null) continue;
      if (k === 'class') el.className = v;
      else if (k === 'text') el.textContent = v;
      else if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
      else el.setAttribute(k, v === true ? '' : v);
    }
    for (const kid of kids.flat(Infinity)) if (kid != null && kid !== false) el.append(kid.nodeType ? kid : document.createTextNode(kid));
    return el;
  };
  const naira = (n) => (FD && FD.naira ? FD.naira(n) : '₦' + Math.round(Number(n) || 0).toLocaleString('en-NG'));
  const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;
  const pct = (n) => String(Number(n)).replace(/\.0+$/, '');
  const day = (iso) => (FD && FD.fmtDay ? FD.fmtDay(iso) : iso);
  const initials = (n) => String(n || '?').split(/\s+/).filter(Boolean).map((p) => p[0]).slice(0, 2).join('').toUpperCase();
  const hue = (s) => { let x = 0; for (const c of String(s)) x = (x * 31 + c.charCodeAt(0)) % 360; return x; };
  const phoneShow = (p) => (p ? String(p).replace(/^\+234/, '0') : '');
  const dlg = $('#mdlg'), body = $('#mbody'), title = $('#mdt');
  const show = (t, ...nodes) => { title.textContent = t; body.replaceChildren(...nodes.filter(Boolean)); if (!dlg.open) dlg.showModal(); };
  $('#mclose').addEventListener('click', () => dlg.close());
  dlg.addEventListener('click', (e) => { if (e.target === dlg) dlg.close(); });
  const field = (label, control, hint) => h('label', { class: 'mfield' }, h('span', { text: label }), control, hint ? h('small', { text: hint }) : null);
  const STATUS = { booked: 'Booked', checked_in: 'In house', checked_out: 'Checked out', cancelled: 'Cancelled' };

  if (!LIVE) {                                                      // the public sample has no guest list
    $('#glist').replaceChildren(h('p', { class: 'er-empty', text: 'Sign in to search your hotel\'s guests.' }));
    $('#gq').disabled = true; release(); return;
  }

  let seq = 0, timer = null;
  const row = (g) => h('div', { class: 'gs-row' },
    h('button', { class: 'gs-main', type: 'button', onclick: () => open(g.id), 'aria-label': 'Open ' + g.name },
      h('span', { class: 'disc', style: `--h:${hue(g.name)}`, 'aria-hidden': 'true', text: initials(g.name) }),
      h('span', { class: 'gs-id' }, h('b', { text: g.name }),
        h('small', { text: [phoneShow(g.phone), g.stays ? plural(g.stays, 'stay', 'stays') : 'no stays yet', g.last_in ? 'last ' + day(g.last_in) : '',
          g.last_room_type ? 'usually ' + g.last_room_type : '', Number(g.usual_discount) > 0 ? pct(g.usual_discount) + '% off usually' : ''].filter(Boolean).join(' · ') }))),
    g.upcoming ? h('span', { class: 'pill ai', text: g.upcoming === 1 ? 'Stay coming' : g.upcoming + ' stays coming' }) : null,
    h('a', { class: 'btn small', href: '/app/bookings.html?book=' + encodeURIComponent(g.id), text: 'Book again' }));

  const load = async () => {
    const my = ++seq, q = $('#gq').value.trim();
    $('#gerr').textContent = '';
    try {
      const rows = my === 1 ? await A.keepTrying(() => A.guests.find(q)) : await A.guests.find(q);
      if (my !== seq) return;
      $('#glist').replaceChildren(...(rows.length ? rows.map(row) : [h('p', { class: 'er-empty', text: q ? 'No guest matches that. Check the spelling, or try the phone number.' : 'No guests yet. They appear here after their first booking.' })]));
      $('#gmeta').textContent = q ? plural(rows.length, 'match', 'matches') : rows.length ? 'Most recent guests. Type to search them all.' : '';
    } catch (e) { if (my === seq) $('#gerr').textContent = e.message || 'Could not load the guests.'; }
    finally { release(); }
  };
  $('#gq').addEventListener('input', () => { clearTimeout(timer); timer = setTimeout(load, 220); });

  const open = async (id) => {
    show('Guest', h('p', { class: 'mhint', text: 'Loading…' }));
    let r;
    try { r = await A.guests.profile(id); } catch (e) { show('Guest', h('p', { class: 'merr', text: e.message })); return; }
    const g = r.guest, t = r.totals;
    const f = { name: h('input', { class: 'minput', type: 'text', maxlength: 80, required: true, value: g.name }),
      phone: h('input', { class: 'minput', type: 'tel', inputmode: 'tel', value: phoneShow(g.phone), placeholder: '0803 000 0000' }),
      notes: h('textarea', { class: 'minput', rows: '3', maxlength: '600', placeholder: 'For example: likes a quiet room, company account, always pays by transfer' }),
      disc: h('input', { class: 'minput', type: 'number', min: '0', max: '100', step: '0.5', inputmode: 'decimal', value: Number(g.usual_discount) > 0 ? pct(g.usual_discount) : '', placeholder: '0' }) };
    f.notes.value = g.notes || '';
    const err = h('p', { class: 'merr', role: 'alert' }), say = h('p', { class: 'mhint', role: 'status', 'aria-live': 'polite' });
    const save = h('button', { class: 'btn', type: 'submit', text: 'Save' });
    const form = h('form', { class: 'msec', onsubmit: async (e) => {
      e.preventDefault(); err.textContent = ''; say.textContent = ''; save.disabled = true;
      try { await A.guests.save({ id: g.id, name: f.name.value, phone: f.phone.value, notes: f.notes.value, usualDiscount: Number(f.disc.value) || 0 }); say.textContent = 'Saved.'; load(); }
      catch (x) { err.textContent = x.message || 'That did not work.'; } finally { save.disabled = false; }
    } },
      h('div', { class: 'mgrid' }, field('Name', f.name), field('Phone number', f.phone)),
      field('Notes', f.notes, 'Only your staff see this.'),
      field('Usual discount (%)', f.disc, 'Fills the discount when you book this guest again. Leave empty for none.'),
      h('div', { class: 'mact' }, save, h('a', { class: 'btn line', href: '/app/bookings.html?book=' + encodeURIComponent(g.id), text: 'Book again' }),
        g.telegram ? h('a', { class: 'btn line', href: '/app/inbox.html?c=' + encodeURIComponent(g.id), text: 'Message on Telegram' }) : null), say, err);
    const stays = r.stays.length ? r.stays.map((s) => h('div', { class: 'gs-stay' },
      h('div', {}, h('b', { text: `${s.room_type}${s.room_number ? ' ' + s.room_number : ''}` }), h('small', { text: `${day(s.check_in)} to ${day(s.check_out)} · ${plural(s.nights, 'night', 'nights')} · ${s.source || 'source not recorded'}` })),
      h('div', { class: 'gs-amt' }, h('b', { text: naira(s.total) }),
        h('small', { text: [STATUS[s.status] || s.status, Number(s.discount_percent) > 0 ? pct(s.discount_percent) + '% off' : '', s.booked_by ? 'by ' + s.booked_by : ''].filter(Boolean).join(' · ') })))) : [h('p', { class: 'mhint', text: 'No stays yet.' })];
    show(g.name,
      h('dl', { class: 'mkv' }, ...[['Stays', String(t.stays)], ['Nights', String(t.nights)], ['Paid in total', naira(t.spent)], ['Discounts received', naira(t.discounts)], ['Guest since', day(String(g.since).slice(0, 10))]]
        .flatMap(([k, v]) => [h('dt', { text: k }), h('dd', { text: v })])),
      form, h('div', { class: 'msec' }, h('h3', { text: 'Stays' }), ...stays));
  };

  $('#gq').focus();
  load();
})();
