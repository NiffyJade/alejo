/* Alejo dashboard: Settings, "Rooms". A manager or the owner adds room types, renames them, changes how many rooms there are and the
   price a night, and switches a type off. Every change goes through the database functions in sql/032_room_types_editor.sql, which check
   the person's role and keep bookings, blocked rooms and Booking.com counts in step with a renamed type. A booking keeps the price it
   was sold at; a new price is for new bookings. Signed in only (the public sample has no rooms to edit). */
(async () => {
  'use strict';
  if (!document.body || document.body.dataset.page !== 'settings') return;
  if (window.AlejoReady) await window.AlejoReady;
  const A = window.Alejo, FD = window.FD;
  const sec = document.getElementById('roomSettings');
  if (!sec || !A || !A.live || !A.rooms || A.denied || !A.can('manager')) return;
  sec.hidden = false;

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
  const dlg = $('#mdlg'), body = $('#mbody'), title = $('#mdt');
  const show = (t, ...nodes) => { title.textContent = t; body.replaceChildren(...nodes.filter(Boolean)); if (!dlg.open) dlg.showModal(); };
  const say = (t) => { const s = $('#roomstatus'); s.textContent = ''; setTimeout(() => { s.textContent = t; }, 40); };
  const naira = (n) => (FD.naira ? FD.naira(n) : '₦' + Number(n).toLocaleString('en-NG'));
  const field = (label, control, hint) => h('label', { class: 'mfield' }, h('span', { text: label }), control, hint ? h('small', { text: hint }) : null);
  const input = (attrs) => h('input', Object.assign({ class: 'minput' }, attrs));
  const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;
  const save = (rt, change) => A.rooms.save({ oldName: rt.name, name: rt.name, total: rt.total, rate: rt.rate, description: rt.description, active: rt.active, ...change });

  // one card per room type: the name, how many rooms and the price a night, a note; Edit and the on-sale switch on the right
  const render = () => {
    const list = FD.roomTypesAll || [];
    const rooms = list.filter((r) => r.active).reduce((a, r) => a + (Number(r.total) || 0), 0);
    $('#roomList').replaceChildren(...(list.length ? [
      h('p', { class: 'd room-sum', text: `${plural(rooms, 'room', 'rooms')} on sale in ${plural(list.filter((r) => r.active).length, 'type', 'types')}.` }),
      ...list.map((rt) => {
        const tog = h('button', { class: 'tog', type: 'button', role: 'switch', 'aria-checked': String(rt.active), 'aria-label': `${rt.name} is on sale` });
        tog.addEventListener('click', async () => {
          if (rt.active && !confirm(`Stop selling ${rt.name}? Existing bookings stay. Alejo, New booking and Booking.com counts stop offering it until you switch it back on.`)) return;
          tog.disabled = true;
          try { await save(rt, { active: !rt.active }); await A.refresh(); say(`${rt.name} is ${rt.active ? 'switched off' : 'on sale again'}.`); }
          catch (e) { say(e.message); tog.disabled = false; }
        });
        return h('div', { class: 'svc-card' + (rt.active ? '' : ' off') },
          h('div', { class: 'svc-main' },
            h('div', { class: 'svc-name' }, h('b', { text: rt.name }), rt.active ? null : h('span', { class: 'pill warn', text: 'Switched off' })),
            h('div', { class: 'svc-price' }, rt.rate > 0 ? naira(rt.rate) : 'No price set', h('small', { text: rt.rate > 0 ? ' a night' : '' }),
              h('small', { text: ' · ' + plural(Number(rt.total) || 0, 'room', 'rooms') })),
            rt.description ? h('p', { class: 'svc-note', text: rt.description }) : null),
          h('div', { class: 'svc-act' }, h('button', { class: 'btn line small', type: 'button', text: 'Edit', 'aria-label': 'Edit ' + rt.name, onclick: () => edit(rt) }),
            h('span', { class: 'svc-sw' }, tog, h('span', { 'aria-hidden': 'true', text: rt.active ? 'On sale' : 'Off' }))));
      })] : [h('p', { class: 'd', text: 'No room types yet. Add the first one, for example Standard, with how many rooms and the price a night.' })]));
  };

  const edit = (rt) => {
    const f = {
      name: input({ type: 'text', required: true, maxlength: 60, autocomplete: 'off', value: rt ? rt.name : '', placeholder: 'For example Standard Room' }),
      total: input({ type: 'number', min: '0', max: '2000', step: '1', required: true, inputmode: 'numeric', value: rt ? String(rt.total) : '' }),
      rate: input({ type: 'number', min: '0', step: 'any', required: true, inputmode: 'decimal', value: rt ? String(rt.rate) : '' }),
      desc: input({ type: 'text', maxlength: 300, autocomplete: 'off', value: rt && rt.description ? rt.description : '', placeholder: 'Optional, for staff' }),
    };
    const err = h('p', { class: 'merr', role: 'alert' });
    const btn = h('button', { class: 'btn', type: 'submit', text: rt ? 'Save' : 'Add room type' });
    const fail = (e) => { err.textContent = e.message || 'That did not work.'; };
    const form = h('form', { class: 'msec', onsubmit: async (e) => {
      e.preventDefault(); err.textContent = ''; btn.disabled = true;
      const name = f.name.value.trim();
      try {
        const r = await A.rooms.save({ oldName: rt ? rt.name : null, name, total: Number(f.total.value), rate: Number(f.rate.value),
          description: f.desc.value.trim(), active: rt ? rt.active : true });
        dlg.close(); await A.refresh();
        say(!rt ? `${name} added. Alejo can sell it now.` : r && r.renamed ? `${rt.name} is now called ${name}. Its bookings moved with it.` : `${name} saved.`);
      } catch (x) { fail(x); } finally { btn.disabled = false; }
    } },
    field('Name', f.name, rt ? 'Renaming moves its bookings, blocked rooms and Booking.com counts to the new name.' : null),
    h('div', { class: 'mgrid' },
      field('Number of rooms', f.total, 'All the rooms of this type, sold or not.'),
      field('Price a night (₦)', f.rate, rt ? 'New bookings get the new price; existing bookings keep theirs.' : null)),
    field('Note', f.desc),
    h('div', { class: 'mact' }, btn, h('button', { class: 'btn line', type: 'button', text: 'Cancel', onclick: () => dlg.close() })),
    rt ? h('div', { class: 'msec' }, h('h3', { text: 'Remove' }), h('p', { class: 'mhint', text: 'Only a room type that was never booked or blocked can be removed. Otherwise switch it off: it stops being sold and nothing is lost.' }),
      h('div', { class: 'mact' }, h('button', { class: 'btn danger', type: 'button', text: 'Remove this room type', onclick: async (ev) => {
        if (!confirm(`Remove ${rt.name}? This cannot be undone.`)) return;
        ev.target.disabled = true; err.textContent = '';
        try { await A.rooms.remove(rt.name); dlg.close(); await A.refresh(); say(`${rt.name} removed.`); } catch (x) { fail(x); ev.target.disabled = false; }
      } }))) : null,
    err);
    show(rt ? 'Edit ' + rt.name : 'Add a room type', form);
    f.name.focus();
  };

  $('#roomAdd').addEventListener('click', () => edit(null));
  window.addEventListener('alejo:data', render);
  render();
})();
