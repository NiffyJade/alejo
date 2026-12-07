/* Alejo dashboard: Settings, "Photos". A manager or the owner adds pictures and says what each shows; the website chat and the
   Telegram bot send them when a guest asks to see something (sql/041). A big phone picture is made smaller before it is sent.
   Signed in only (the public sample has no pictures). */
(async () => {
  'use strict';
  if (!document.body || document.body.dataset.page !== 'settings') return;
  if (window.AlejoReady) await window.AlejoReady;
  const A = window.Alejo, FD = window.FD;
  const sec = document.getElementById('photoSettings');
  if (!sec || !A || !A.live || !A.photos || A.denied || !A.can('manager')) return;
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
  const say = (t) => { const s = $('#photostatus'); s.textContent = ''; setTimeout(() => { s.textContent = t; }, 40); };
  const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;
  let photos = [];

  // what a picture can show: this hotel's rooms and services, the usual places, and whatever it already has pictures of
  const subjects = () => {
    const seen = new Map();
    for (const name of [...(FD.roomTypesAll || []).map((r) => r.name), ...(FD.servicesAll || []).map((s) => s.name),
      'Pool', 'Gym', 'Restaurant', 'Bar', 'Event Hall', 'Reception', 'Outside view', ...photos.map((p) => p.subject)]) {
      const key = String(name || '').trim().toLowerCase();
      if (key && !seen.has(key)) seen.set(key, String(name).trim());
    }
    return [...seen.values()];
  };

  const render = () => {
    const groups = new Map();
    for (const p of photos) {
      const key = p.subject.toLowerCase();
      if (!groups.has(key)) groups.set(key, { name: p.subject, items: [] });
      groups.get(key).items.push(p);
    }
    $('#photoList').replaceChildren(...(photos.length ? [
      h('p', { class: 'd', text: `${plural(photos.length, 'picture', 'pictures')} of ${plural(groups.size, 'thing', 'things')}. A guest is sent up to 4 of one thing, oldest first.` }),
      ...[...groups.values()].sort((a, b) => a.name.localeCompare(b.name)).map((g) => h('div', { class: 'photo-group' },
        h('h3', { text: `${g.name} (${g.items.length})` }),
        h('div', { class: 'photo-grid' }, g.items.map((p, i) => h('div', { class: 'photo' },
          h('a', { href: A.photos.url(p.path), target: '_blank', rel: 'noopener' }, h('img', { src: A.photos.url(p.path), alt: `${g.name}, picture ${i + 1}`, loading: 'lazy' })),
          h('button', { type: 'button', text: '×', 'aria-label': `Remove ${g.name} picture ${i + 1}`, onclick: async (ev) => {
            if (!confirm(`Remove this picture of ${g.name}? This cannot be undone.`)) return;
            ev.target.disabled = true;
            try { await A.photos.remove(p); photos = photos.filter((x) => x.id !== p.id); render(); say('Picture removed.'); }
            catch (e) { say(e.message); ev.target.disabled = false; }
          } }))))))] : [h('p', { class: 'd', text: 'No pictures yet. Add some of each room, the pool, the hall: whatever guests ask to see.' })]));
  };

  const load = async () => {
    try { photos = await A.photos.list(); render(); }
    catch (e) { $('#photoList').replaceChildren(h('p', { class: 'merr', text: 'Could not load the pictures. ' + e.message }), h('button', { class: 'btn line small', type: 'button', text: 'Try again', onclick: load })); }
  };

  // at most 1600px on the long side, as JPEG: quick for guests on mobile data and well inside the size limit
  const shrink = async (file) => {
    let bmp;
    try { bmp = await createImageBitmap(file); } catch (e) { throw new Error(`${file.name} could not be read. Use a JPG or PNG picture.`); }
    const k = Math.min(1, 1600 / Math.max(bmp.width, bmp.height));
    const c = h('canvas', { width: Math.round(bmp.width * k), height: Math.round(bmp.height * k) });
    const g = c.getContext('2d');
    g.fillStyle = '#fff'; g.fillRect(0, 0, c.width, c.height);        // a see-through PNG gets a white background
    g.drawImage(bmp, 0, 0, c.width, c.height);
    bmp.close();
    return new Promise((res, rej) => c.toBlob((b) => (b ? res(b) : rej(new Error(`${file.name} could not be prepared.`))), 'image/jpeg', 0.82));
  };

  const add = () => {
    const pick = h('select', { class: 'minput' }, subjects().map((s) => h('option', { value: s, text: s })), h('option', { value: '', text: 'Something else…' }));
    const other = h('input', { class: 'minput', type: 'text', maxlength: 60, autocomplete: 'off', placeholder: 'For example Conference Room' });
    const otherWrap = h('label', { class: 'mfield', hidden: true }, h('span', { text: 'What is it?' }), other);
    pick.addEventListener('change', () => { otherWrap.hidden = pick.value !== ''; if (!otherWrap.hidden) other.focus(); });
    const files = h('input', { type: 'file', accept: 'image/jpeg,image/png,image/webp', multiple: true, required: true });
    const note = h('p', { class: 'mhint', role: 'status' });
    const err = h('p', { class: 'merr', role: 'alert' });
    const btn = h('button', { class: 'btn', type: 'submit', text: 'Add' });
    const form = h('form', { class: 'msec', onsubmit: async (e) => {
      e.preventDefault(); err.textContent = '';
      const subject = (pick.value || other.value).trim(), list = [...files.files];
      if (!subject) { err.textContent = 'Say what the pictures show.'; return; }
      if (!list.length) { err.textContent = 'Choose at least one picture.'; return; }
      if (list.length > 12) { err.textContent = 'Add up to 12 at a time.'; return; }
      btn.disabled = true;
      let done = 0;
      try {
        for (const file of list) {
          note.textContent = `Sending ${done + 1} of ${list.length}…`;
          await A.photos.add(subject, await shrink(file));
          done++;
        }
        dlg.close(); await load(); say(`${plural(done, 'picture', 'pictures')} of ${subject} added. Guests can ask to see them now.`);
      } catch (x) {
        note.textContent = done ? `${done} of ${list.length} were added before this one.` : '';
        err.textContent = x.message || 'That did not work.';
        if (done) await load();
      } finally { btn.disabled = false; }
    } },
    h('label', { class: 'mfield' }, h('span', { text: 'What do they show?' }), pick), otherWrap,
    h('label', { class: 'mfield' }, h('span', { text: 'Pictures' }), files, h('small', { text: 'JPG or PNG, up to 12 at a time. Only add pictures you are happy for anyone to see.' })),
    h('div', { class: 'mact' }, btn, h('button', { class: 'btn line', type: 'button', text: 'Cancel', onclick: () => dlg.close() })), note, err);
    title.textContent = 'Add pictures';
    body.replaceChildren(form);
    if (!dlg.open) dlg.showModal();
    pick.focus();
  };

  $('#photoAdd').addEventListener('click', add);
  load();
})();
