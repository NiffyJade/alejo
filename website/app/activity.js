/* Alejo dashboard: Activity. What each login did, and when (managers and the owner). Signed in, the figures come from activity_summary and
   activity_feed (sql/038), which the database writes itself from the tables staff change and only shows to managers and the owner.
   A change made by the bot or the scheduler has no login and is shown as "Alejo (automatic)". Times are the hotel's own. */
(async () => {
  'use strict';
  if (!document.body || document.body.dataset.page !== 'activity') return;
  const release = window.AlejoBoot ? window.AlejoBoot.hold() : () => {};
  if (window.AlejoReady) await window.AlejoReady;
  const A = window.Alejo, FD = window.FD, E = window.EarnCore, LIVE = !!(A && A.live);
  if (LIVE && A.denied) { release(); return; }                       // live.js has already explained that this page is for managers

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
  if (!LIVE) { $('#acFeed').replaceChildren(h('p', { class: 'er-empty', text: 'Sign in as a manager or the owner to see what your team did.' })); $('#acPeople').replaceChildren(); release(); return; }

  const TZ = (A.hotel && A.hotel() && A.hotel().timezone) || 'Africa/Lagos';
  const today = (FD && FD.NOW && FD.NOW.date) || new Date().toISOString().slice(0, 10);
  const KINDS = { booking_created: 'Bookings made', checked_in: 'Check-ins', checked_out: 'Check-outs', booking_cancelled: 'Cancellations', booking_deleted: 'Bookings deleted', payment: 'Payments', payment_removed: 'Payments undone', refund: 'Refunds',
    discount_changed: 'Discounts', room_assigned: 'Room numbers', dates_changed: 'Date changes', room_changed: 'Room upgrades', rooms_blocked: 'Rooms blocked', block_removed: 'Blocks removed',
    service_booked: 'Event hall, gym, pool bookings', service_cancelled: 'Service cancellations', room_type_changed: 'Room types', service_changed: 'Services sold',
    setting_changed: 'Settings', answer_changed: 'Answers', guest_edited: 'Guest details', team_changed: 'Team', signed_in: 'Sign-ins' };
  const ROLE = { staff: 'Front desk', manager: 'Manager', owner: 'Owner' };
  let preset = 'today', range = E.presetRange('today', today), who = '', kind = '', seq = 0;

  // the start of a local day in the hotel's time zone, as an instant
  const startOf = (iso) => {
    const guess = new Date(iso + 'T00:00:00Z');
    const p = new Intl.DateTimeFormat('en-GB', { timeZone: TZ, hourCycle: 'h23', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit' }).formatToParts(guess);
    const g = (t) => Number(p.find((x) => x.type === t).value);
    return new Date(guess.getTime() - (Date.UTC(g('year'), g('month') - 1, g('day'), g('hour'), g('minute'), g('second')) - guess.getTime())).toISOString();
  };
  const hhmm = (iso) => new Date(iso).toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit', hourCycle: 'h12', timeZone: TZ });
  const dayOf = (iso) => new Date(iso).toLocaleDateString('en-CA', { timeZone: TZ });
  const who2 = (r) => (r.actor ? (r.name || r.actor_name || r.actor.split('@')[0]) : 'Alejo (automatic)');

  const paintTabs = () => {
    document.querySelectorAll('#acTabs .tab').forEach((b) => b.setAttribute('aria-pressed', String(b.dataset.p === preset)));
    $('#acCustom').hidden = preset !== 'custom'; $('#acTabs [data-p=custom]').setAttribute('aria-expanded', String(preset === 'custom'));
  };
  $('#acTabs').addEventListener('click', (e) => {
    const b = e.target.closest('.tab'); if (!b) return;
    preset = b.dataset.p; paintTabs();
    if (preset === 'custom') { $('#acFrom').value = range.from; $('#acTo').value = range.to; $('#acFrom').max = $('#acTo').max = today; $('#acFrom').focus(); return; }
    range = E.presetRange(preset, today); load();
  });
  $('#acCustom').addEventListener('submit', (e) => {
    e.preventDefault();
    const f = $('#acFrom').value, t = $('#acTo').value;
    if (!f || !t) return;
    if (t < f) { $('#acErr').textContent = 'Choose a start date on or before the end date.'; return; }
    if (E.span(f, t) > 92) { $('#acErr').textContent = 'Choose a period of 92 days or less.'; return; }
    range = { from: f, to: t }; load();
  });
  $('#acWho').addEventListener('change', () => { who = $('#acWho').value; loadFeed(); });
  $('#acKind').addEventListener('change', () => { kind = $('#acKind').value; loadFeed(); });
  for (const [k, v] of Object.entries(KINDS)) $('#acKind').append(h('option', { value: k, text: v }));

  const bounds = () => ({ from: startOf(range.from), to: startOf(E.add(range.to, 1)) });

  const renderPeople = (rows) => {
    const cell = (label, v) => h('td', { class: 'num', 'data-th': label, text: v ? String(v) : '–' });
    $('#acPeopleNote').textContent = E.rangeLabel(range.from, range.to);
    // the person picker lists everyone who did something in the period (plus the automatic changes)
    const keep = $('#acWho').value;
    $('#acWho').replaceChildren(h('option', { value: '', text: 'Everyone' }), ...rows.map((r) => h('option', { value: r.actor || '(automatic)', text: who2(r) })));
    $('#acWho').value = [...$('#acWho').options].some((o) => o.value === keep) ? keep : ''; who = $('#acWho').value;
    if (!rows.length) { $('#acPeople').replaceChildren(h('p', { class: 'er-empty', text: 'Nothing was recorded in this period.' })); return; }
    $('#acPeople').replaceChildren(h('table', {}, h('caption', { class: 'sr', text: 'What each login did' }),
      h('thead', {}, h('tr', {}, ['Person', 'Actions', 'Bookings', 'Check-ins', 'Check-outs', 'Payments', 'Discounts', 'Cancelled', 'Last active'].map((x, i) => h('th', { scope: 'col', class: i && i < 8 ? 'num' : null, text: x })))),
      h('tbody', {}, rows.map((r) => h('tr', { class: 'ac-prow' + ((r.actor || '(automatic)') === who ? ' on' : ''), tabindex: '0', 'aria-label': 'Show only ' + who2(r),
        onclick: () => { who = r.actor || '(automatic)'; $('#acWho').value = who; loadFeed(); renderPeople(rows); },
        onkeydown: (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); e.currentTarget.click(); } } },
        h('td', {}, h('b', { text: who2(r) }), r.role ? h('small', { text: ' ' + (ROLE[r.role] || r.role) }) : r.actor ? h('small', { text: ' ' + r.actor }) : h('small', { text: ' the bot and scheduler' })),
        cell('Actions', r.actions), cell('Bookings', r.bookings), cell('Check-ins', r.check_ins), cell('Check-outs', r.check_outs), cell('Payments', r.payments), cell('Discounts', r.discounts), cell('Cancelled', r.cancellations),
        h('td', { 'data-th': 'Last active', text: r.last ? (dayOf(r.last) === today ? 'Today ' : E.dayLabel(dayOf(r.last)) + ' ') + hhmm(r.last) : '–' }))))));
  };

  const renderFeed = (rows) => {
    const el = $('#acFeed');
    $('#acNote').textContent = rows.length >= 300 ? 'Showing the latest 300. Narrow the period or choose a person to see more.' : '';
    if (!rows.length) { el.replaceChildren(h('p', { class: 'er-empty', text: who || kind ? 'Nothing matches those filters in this period.' : 'Nothing was recorded in this period.' })); return; }
    const out = []; let last = '';
    for (const r of rows) {
      const d = dayOf(r.at);
      if (d !== last) { last = d; out.push(h('h3', { class: 'ac-day', text: d === today ? 'Today, ' + E.longDay(d) : E.longDay(d) })); }
      out.push(h('div', { class: 'ac-row' + (r.actor ? '' : ' auto') },
        h('time', { datetime: r.at, text: hhmm(r.at) }),
        h('div', {}, h('div', { class: 'ac-who' }, h('b', { text: who2({ actor: r.actor, name: r.actor_name }) }), r.actor_role ? h('span', { class: 'pill', text: ROLE[r.actor_role] || r.actor_role }) : null),
          h('p', { text: r.summary }))));
    }
    el.replaceChildren(...out);
  };

  const loadFeed = async () => {
    const my = ++seq, b = bounds();
    try {
      const rows = await A.activity.feed({ from: b.from, to: b.to, actor: who, action: kind, limit: 300 });
      if (my === seq) { $('#acErr').textContent = ''; renderFeed(rows || []); }
    } catch (e) { if (my === seq) $('#acErr').textContent = e.message || 'Could not load the activity.'; }
  };
  let first = true;
  const load = async () => {
    $('#acErr').textContent = '';
    const b = bounds();
    try {
      const get = () => A.activity.summary({ from: b.from, to: b.to });
      const people = first ? await A.keepTrying(get) : await get();
      first = false;
      renderPeople(people || []);
      await loadFeed();
    } catch (e) { $('#acErr').textContent = /Only a manager/.test(e.message) ? 'The activity log is for managers and the owner.' : /activity_summary|Could not find/i.test(e.message) ? 'The activity log is not switched on yet.' : e.message; }
    finally { release(); }
  };

  paintTabs();
  load();
})();
