/* The guest's side of the desk check-in form (sql/063, 068). desk.html?h=<hotel slug>; &tablet=1 for a tablet left at the desk, which
   clears itself for the next guest. The guest picks the day they arrive and the day they leave, their rooms and their details.
   Nothing is booked here: the entry waits on the dashboard until staff take the payment. */
(() => {
  'use strict';
  const SB = 'https://uavlejanscnsvjdxfslh.supabase.co';
  const ANON = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InVhdmxlamFuc2Nuc3ZqZHhmc2xoIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTMwMDcyODUsImV4cCI6MjEwODU4MzI4NX0.wDbPMD4BHF9ZpkgTwyAub-pyYQgsY93FSdQaUNlrJRA';   // public by design
  const q = new URLSearchParams(location.search), slug = q.get('h') || '', tablet = q.has('tablet');
  const $ = (id) => document.getElementById(id);
  const KEY = 'alejo_desk_' + slug;
  let data = null, nights = 1, ci = '', co = '', qty = {}, token = '', idle = null, tick = null;

  const uid = () => (crypto.randomUUID ? crypto.randomUUID() : Date.now().toString(36) + '-' + Math.random().toString(36).slice(2) + Math.random().toString(36).slice(2));
  const naira = (n) => '₦' + Math.round(n).toLocaleString('en-NG');
  const add = (iso, n) => new Date(Date.parse(iso + 'T00:00:00Z') + n * 86400000).toISOString().slice(0, 10);
  const between = (a, b) => Math.round((Date.parse(b + 'T00:00:00Z') - Date.parse(a + 'T00:00:00Z')) / 86400000);
  const isDay = (d) => /^\d{4}-\d{2}-\d{2}$/.test(d || '') && !isNaN(Date.parse(d + 'T00:00:00Z'));
  const dayName = (iso) => new Date(Date.parse(iso + 'T00:00:00Z')).toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short', timeZone: 'UTC' });
  const when = (iso) => (data && iso === data.today ? 'Today · ' : data && iso === add(data.today, 1) ? 'Tomorrow · ' : '') + dayName(iso);
  const plural = (n) => n + (n === 1 ? ' night' : ' nights');
  const save = (o) => { if (tablet) return; try { sessionStorage.setItem(KEY, JSON.stringify(o)); } catch (e) { /* private mode */ } };
  const load = () => { try { return JSON.parse(sessionStorage.getItem(KEY) || 'null'); } catch (e) { return null; } };

  const rpc = async (fn, args) => {
    const r = await fetch(SB + '/rest/v1/rpc/' + fn, { method: 'POST', headers: { apikey: ANON, authorization: 'Bearer ' + ANON, 'content-type': 'application/json' }, body: JSON.stringify(args) });
    if (!r.ok) throw new Error('request ' + r.status);
    return r.json();
  };

  const state = (text, retry) => {
    $('form').hidden = $('done').hidden = true;
    const box = $('state');
    box.hidden = false; box.textContent = text;
    if (retry) { const b = document.createElement('button'); b.type = 'button'; b.className = 'quiet'; b.textContent = 'Try again'; b.addEventListener('click', start); box.append(b); }
  };
  const fail = (text) => { const e = $('err'); e.textContent = text || ''; e.hidden = !text; if (text) e.scrollIntoView({ block: 'center' }); };

  const chosen = () => (data ? data.rooms.filter((r) => qty[r.type] > 0) : []);
  const totals = () => {
    const rooms = chosen(), count = rooms.reduce((s, r) => s + qty[r.type], 0);
    const priced = rooms.every((r) => Number(r.rate) > 0);
    $('what').textContent = count ? `${count} room${count === 1 ? '' : 's'}, ${plural(nights)}` : 'Choose a room';
    $('total').textContent = count && priced ? naira(rooms.reduce((s, r) => s + qty[r.type] * r.rate * nights, 0)) : '';
    if (data && ci) {
      $('ci').min = data.today; $('ci').max = data.last_day; $('co').min = add(ci, 1); $('co').max = add(ci, 30);
      $('ci').value = ci; $('co').value = co;
      $('ciDay').textContent = when(ci); $('coDay').textContent = when(co);
      $('stay').textContent = plural(nights) + ' in all';
    }
  };
  const drawRooms = () => {
    const count = () => Object.values(qty).reduce((s, n) => s + n, 0);
    $('rooms').replaceChildren(...data.rooms.map((r) => {
      qty[r.type] = Math.min(qty[r.type] || 0, r.free);
      const row = document.createElement('div'), text = document.createElement('div'), name = document.createElement('b'), price = document.createElement('small');
      row.className = 'room';
      name.textContent = r.type;
      price.textContent = Number(r.rate) > 0 ? naira(r.rate) + ' a night' : 'Ask at the desk for the price';
      text.append(name, price); row.append(text);
      if (r.free < 1) { const f = document.createElement('span'); f.className = 'full'; f.textContent = 'Fully booked'; row.append(f); return row; }
      const step = document.createElement('div'), out = document.createElement('output');
      const btn = (label, say, d) => { const b = document.createElement('button'); b.type = 'button'; b.textContent = label; b.setAttribute('aria-label', say + ' ' + r.type); b.addEventListener('click', () => { qty[r.type] += d; fail(''); paint(); }); return b; };
      const less = btn('−', 'One less', -1), more = btn('+', 'One more', 1);
      const paint = () => { out.textContent = qty[r.type]; less.disabled = qty[r.type] <= 0; more.disabled = qty[r.type] >= r.free; totals(); };
      step.className = 'step'; step.append(less, out, more); row.append(step); paint();
      more.addEventListener('click', () => { if (count() > 10) { qty[r.type] -= 1; paint(); fail('For more than 10 rooms, please speak to the desk.'); } });
      return row;
    }));
    totals();
  };

  // the hotel keeps the days inside what it allows (from today up to 60 days ahead, at most 30 nights) and says which rooms are free on them
  const fetchForm = async () => {
    const r = await rpc('desk_form', ci ? { p_slug: slug, p_nights: nights, p_check_in: ci, p_check_out: co } : { p_slug: slug, p_nights: nights });
    if (!r.ok) return false;
    data = r;
    ci = r.check_in; co = r.check_out; nights = r.nights;
    $('hotel').textContent = r.hotel;
    document.title = 'Check in · ' + r.hotel;
    drawRooms();
    return true;
  };

  const blank = () => {
    clearInterval(tick); clearTimeout(idle);
    token = uid(); qty = {}; nights = 1; ci = co = '';
    $('form').reset(); fail('');
    try { sessionStorage.removeItem(KEY); } catch (e) { /* private mode */ }
    start();
  };
  const showDone = (no, what, handled) => {
    $('state').hidden = $('form').hidden = true;
    $('done').hidden = false;
    $('doneNo').textContent = no;
    $('doneTitle').textContent = handled ? 'The desk already has your details' : 'Sent to the front desk';
    $('doneWhat').textContent = what;
    $('edit').hidden = handled;
    $('doneHint').textContent = handled ? 'If something has changed, please tell the staff at the desk.' : 'Please go to the desk with this number to pay and collect your key.';
    window.scrollTo(0, 0);
    clearInterval(tick); clearTimeout(idle);
    if (tablet) {                                                 // the next guest must not see this one's details
      let left = 30;
      const sayLeft = () => { $('countdown').textContent = 'This screen clears in ' + left + ' seconds.'; };
      $('countdown').hidden = false; sayLeft();
      tick = setInterval(() => { left -= 1; if (left <= 0) blank(); else sayLeft(); }, 1000);
    }
  };

  async function start() {
    state('Loading…');
    try {
      if (!slug || !(await fetchForm())) return state('This form is not open. Please go to the front desk.');
    } catch (e) { return state('Could not reach the hotel. Check your internet connection, or go to the front desk.', true); }
    $('state').hidden = $('done').hidden = true;
    $('form').hidden = false;
    totals();
  }

  const REASONS = {
    name: 'Please enter your full name.', phone: 'Please enter a phone number the hotel can reach you on.',
    nights: 'Check out must be after check in, and no more than 30 nights.', dates: 'Please choose an arrival day from today up to 60 days ahead.',
    rooms: 'Please choose a room.', busy: 'The form is very busy. Please go to the front desk.', closed: 'This form is not open. Please go to the front desk.',
  };
  $('form').addEventListener('submit', async (e) => {
    e.preventDefault();
    fail('');
    const rooms = chosen().map((r) => ({ type: r.type, qty: qty[r.type] }));
    const name = $('name').value.trim(), phone = $('phone').value.trim();
    if (!rooms.length) return fail(REASONS.rooms);
    if (name.length < 2) { $('name').focus(); return fail(REASONS.name); }
    if (phone.replace(/\D/g, '').length < 7) { $('phone').focus(); return fail(REASONS.phone); }
    const what = rooms.map((r) => r.qty + ' × ' + r.type).join(', ') + ' · ' + dayName(ci) + ' to ' + dayName(co) + ' (' + plural(nights) + ')' + ($('total').textContent ? ' · ' + $('total').textContent : '');
    $('send').disabled = true; $('send').textContent = 'Sending…';
    try {
      const r = await rpc('desk_submit', { p_slug: slug, p_token: token, p_name: name, p_phone: phone, p_rooms: rooms, p_nights: nights, p_check_in: ci, p_check_out: co,
        p_pay: (document.querySelector('input[name=pay]:checked') || {}).value || null, p_note: $('notes').value.trim() || null });
      if (r.ok) { save({ token, no: r.no, what }); showDone(r.no, what, r.handled); }
      else if (r.reason === 'sold_out') { await fetchForm(); fail((r.room_type || 'That room') + ' is not free on those days. Please choose again.'); }
      else fail(REASONS[r.reason] || 'That did not go through. Please go to the front desk.');
    } catch (x) { fail('Not sent. Check your internet connection and press Send again, or go to the front desk.'); }
    finally { $('send').disabled = false; $('send').textContent = 'Send to the front desk'; }
  });

  // the guest changes a day: check out follows check in so the stay keeps its length, and the rooms are checked again for the new days
  let asking = 0;
  const refetch = async () => {
    const mine = ++asking;
    totals();
    try { await fetchForm(); if (mine !== asking) return; } catch (e) { /* sending checks again */ }
  };
  $('ci').addEventListener('change', () => {
    const v = $('ci').value;
    if (!isDay(v) || !data) return totals();                      // cleared: the last day comes back
    ci = v < data.today ? data.today : v > data.last_day ? data.last_day : v;
    co = add(ci, nights);
    fail(''); refetch();
  });
  $('co').addEventListener('change', () => {
    const v = $('co').value;
    if (!isDay(v) || !ci) return totals();
    co = v <= ci ? add(ci, 1) : between(ci, v) > 30 ? add(ci, 30) : v;
    nights = between(ci, co);
    fail(''); refetch();
  });
  $('edit').addEventListener('click', () => { clearInterval(tick); $('countdown').hidden = true; $('done').hidden = true; $('form').hidden = false; });
  $('again').addEventListener('click', blank);
  if (tablet) {                                                   // a half-filled form left behind is cleared after two quiet minutes
    const touched = () => { clearTimeout(idle); idle = setTimeout(() => { if (!$('form').hidden && ($('name').value || $('phone').value || chosen().length)) blank(); }, 120000); };
    ['pointerdown', 'keydown', 'input'].forEach((ev) => document.addEventListener(ev, touched));
  }

  // on the guest's own phone, reloading the page keeps their number and lets them correct the same entry
  const kept = tablet ? null : load();
  token = (kept && kept.token) || uid();
  if (kept && kept.no) start().then(() => { if (!$('form').hidden) showDone(kept.no, kept.what || '', false); });
  else start();
})();
