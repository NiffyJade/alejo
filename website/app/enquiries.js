/* Alejo dashboard: Enquiries. Who asked, who booked, who needed a person, and who is still thinking about it.
   Signed in, the figures come from the database function enquiry_report (sql/018_enquiries.sql) and count Telegram conversations from the
   day the bot started logging every message. Signed out, the public sample dashboard shows made-up figures, labelled as such.
   The switch for following up unfinished bookings is the setting FOLLOWUP_ENABLED (the scheduler reads it). */
(async () => {
  'use strict';
  if (!document.body || document.body.dataset.page !== 'enquiries') return;
  const releaseBoot = window.AlejoBoot ? window.AlejoBoot.hold() : () => {};   // the outlines stay until the report is drawn (boot.js)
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
  const pct = (a, b) => (b ? Math.round((100 * a) / b) : 0);
  const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;
  const ago = (iso) => { const m = Math.max(1, Math.round((Date.now() - Date.parse(iso)) / 60000)); return m < 60 ? m + ' min ago' : m < 1440 ? Math.round(m / 60) + ' h ago' : Math.round(m / 1440) + ' d ago'; };
  const dayLabel = (iso) => new Date(iso).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', timeZone: ((window.Alejo && window.Alejo.hotel && window.Alejo.hotel() && window.Alejo.hotel().timezone) || 'Africa/Lagos') });

  // made-up figures for the public sample dashboard
  const SAMPLE = (days) => {
    const k = days === 7 ? 1 : 3.7, s = (n) => Math.round(n * k);
    return { days, sample: true, tracking_since: null, enquiries: s(46), asked_rooms: s(29), wanted_booking: s(17), booked: s(9), booked_of_room_enquiries: s(9), needed_person: s(8),
      answered_alone: s(38), after_hours: s(14), median_staff_reply_minutes: 11, followups_sent: s(6), booked_after_followup: s(2), lost: s(5),
      open: [{ name: 'Tunde A.', room_type: 'Deluxe', check_in: '2026-10-30', check_out: '2026-11-01', last_at: new Date(Date.now() - 3 * 3600e3).toISOString(), followed_up: true },
        { name: 'Ngozi E.', room_type: 'Standard', check_in: '2026-11-02', check_out: '2026-11-03', last_at: new Date(Date.now() - 26 * 3600e3).toISOString(), followed_up: true },
        { name: 'Someone on Telegram', room_type: null, last_at: new Date(Date.now() - 50 * 60e3).toISOString(), followed_up: false }] };
  };

  let days = 7, loading = 0, lastReport = null;
  const followupOn = () => String((window.FD_FACTS || {}).FOLLOWUP_ENABLED || 'yes').toLowerCase() !== 'no';

  const kpi = (label, value, note) => h('div', {}, h('b', { text: String(value) }), h('span', { text: label }), h('small', { text: note }));
  const render = (r) => {
    const note = $('#eqnote');
    if (r.sample) note.textContent = 'Sample figures for a hotel like yours. Sign in to see your own.';
    else if (!r.tracking_since) note.textContent = 'Nothing recorded yet. Counting starts with the next message a guest sends on Telegram.';
    else if (Date.parse(r.tracking_since) > Date.now() - days * 86400000) note.textContent = `Counting from ${dayLabel(r.tracking_since)}: earlier chats were not recorded, so the days before show nothing.`;
    else note.textContent = '';

    const withRooms = r.asked_rooms;
    $('#eqkpis').replaceChildren(
      kpi('Enquiries', r.enquiries, `conversations in ${r.days} days`),
      kpi('Asked about rooms', r.asked_rooms, `${pct(r.asked_rooms, r.enquiries)}% of enquiries`),
      kpi('Booked', r.booked, withRooms ? `${pct(r.booked_of_room_enquiries, withRooms)}% of those who asked about rooms` : 'nobody asked about rooms yet'),
      kpi('Answered by Alejo alone', r.answered_alone, `${pct(r.answered_alone, r.enquiries)}% of enquiries`),
      kpi('Needed a person', r.needed_person, r.median_staff_reply_minutes != null ? `staff replied in ${r.median_staff_reply_minutes} min (typical)` : 'no staff replies in this period'),
      kpi('After hours', r.after_hours, 'started between 9 PM and 8 AM'));

    const steps = [['Sent a message', r.enquiries], ['Asked about rooms or dates', r.asked_rooms], ['Wanted to book', r.wanted_booking], ['Booked', r.booked]];
    const top = Math.max(1, r.enquiries);
    $('#eqfunnel').replaceChildren(...steps.map(([label, n]) => h('div', { class: 'frow' }, h('span', { text: label }),
      h('span', { class: 'bar', role: 'img', 'aria-label': `${n} of ${r.enquiries}` }, h('i', { style: `width:${n ? Math.max(2, pct(n, top)) : 0}%` })), h('b', { text: String(n) }))));

    const open = r.open || [];
    $('#eqopen').replaceChildren(...(open.length ? open.map((o) => h('div', { class: 'tr cols-q', role: 'row' },
      h('div', { class: 'id' }, h('div', {}, h('b', { text: o.name || 'Someone on Telegram' }), o.phone ? h('small', { text: o.phone }) : null)),
      h('div', {}, o.room_type && o.check_in ? `${o.room_type}, ${FD.fmtDay(o.check_in)} to ${FD.fmtDay(o.check_out)}` : 'Asked about rooms, no dates yet'),
      h('div', { text: ago(o.last_at) }),
      h('div', {}, h('span', { class: 'pill ' + (o.followed_up ? 'pos' : ''), text: o.followed_up ? 'Follow-up sent' : (followupOn() ? 'Not yet' : 'Off') })))) :
      [h('p', { class: 'foot-note', text: 'Nobody is waiting. Everyone who asked about rooms has either booked or is more than 3 days old.' })]));
    $('#eqlost').textContent = r.lost ? `${plural(r.lost, 'person', 'people')} asked about rooms in this period, did not book and went quiet for more than 3 days.` : '';

    $('#eqfustats').textContent = `${plural(r.followups_sent, 'follow-up', 'follow-ups')} sent in this period. ${plural(r.booked_after_followup, 'guest', 'guests')} booked afterwards.`;
  };

  const paintToggle = () => {
    const t = $('#eqtoggle');
    t.setAttribute('aria-checked', String(followupOn()));
    t.disabled = !LIVE;
    $('#eqfustate').textContent = LIVE ? (followupOn() ? 'On' : 'Off') : 'On (sample)';
  };
  $('#eqtoggle').addEventListener('click', async () => {
    const t = $('#eqtoggle'), want = followupOn() ? 'no' : 'yes';
    t.disabled = true;
    try { await A.saveFact('FOLLOWUP_ENABLED', want); await A.refresh(); $('#eqstatus').textContent = want === 'yes' ? 'Follow-ups are on.' : 'Follow-ups are off. No more will be sent.'; }
    catch (e) { $('#eqstatus').textContent = e.message || 'Could not change that.'; }
    paintToggle();
    if (lastReport) render(lastReport);                          // the list says Not yet / Off depending on the switch
  });

  const load = async () => {
    const mine = ++loading;
    try {
      const r = LIVE ? await (lastReport ? A.report(days) : A.keepTrying(() => A.report(days))) : SAMPLE(days);   // the first load waits out network problems
      if (mine !== loading) return;
      lastReport = r; render(r); $('#eqerr').textContent = '';
    } catch (e) { if (mine === loading) $('#eqerr').textContent = 'Could not load the figures: ' + (e.message || 'try again.'); }
  };
  // what visitors asked the chat on the hotel's own website (sql/053), one box per chat, the newest chat first
  const SAMPLE_CHATS = () => {
    const at = (min) => new Date(Date.now() - min * 60e3).toISOString();
    return [{ convo: 'b', at: at(40), question: 'Do you have a swimming pool?', reply: "I don't have that information. Leave your name and phone number and the front desk will get back to you.", outcome: 'unanswered' },
      { convo: 'a', at: at(200), question: 'What time is check-in?', reply: 'Check-in is from 2 pm and check-out is by 12 noon.', outcome: 'answered' }];
  };
  const when = (iso) => new Date(iso).toLocaleString('en-GB', { weekday: 'short', day: 'numeric', month: 'short', hour: 'numeric', minute: '2-digit', hourCycle: 'h12',
    timeZone: ((A && A.hotel && A.hotel() && A.hotel().timezone) || 'Africa/Lagos') }).replace(/\b[ap]m\b/, (x) => x.toUpperCase());
  const PAGE = 10;
  let chats = [], shown = PAGE, chatLoad = 0, chatsLoaded = false;

  const talk = (ms) => {
    const missed = ms.some((m) => m.outcome === 'unanswered');
    return h('article', { class: 'wc-talk' },
      h('div', { class: 'wc-head' }, h('b', { text: when(ms[0].at) }), h('span', { text: plural(ms.length, 'question', 'questions') }),
        ms.some((m) => m.outcome === 'staff') && h('span', { class: 'pill warn', text: 'Needs a person' }),
        missed && h('span', { class: 'pill neg', text: 'Could not answer' })),
      ms.map((m) => [h('p', { class: 'wc-q' }, h('span', { class: 'sr', text: 'Visitor: ' }), m.question), h('p', { class: 'wc-a' }, h('span', { class: 'sr', text: 'Alejo: ' }), m.reply)]),
      missed && h('a', { class: 'wc-fix', href: '/app/knowledge.html', text: 'Add the missing answer in Facts' }));
  };
  const renderChats = () => {
    const byChat = new Map();                                     // rows come newest first, so the chats are in order of their latest message
    for (const m of chats) { if (!byChat.has(m.convo)) byChat.set(m.convo, []); byChat.get(m.convo).unshift(m); }
    const list = [...byChat.values()];
    $('#wclist').replaceChildren(...(list.length ? list.slice(0, shown).map(talk) :
      [h('p', { class: 'foot-note', text: `No website chats in the last ${days} days. Chats appear here once the chat window on your website is used.` })]));
    $('#wcmore').hidden = list.length <= shown;
  };
  const loadChats = async () => {
    const mine = ++chatLoad;
    try {
      const rows = LIVE ? await (chatsLoaded ? A.webChats(days) : A.keepTrying(() => A.webChats(days))) : SAMPLE_CHATS();
      if (mine !== chatLoad) return;
      chats = rows || []; chatsLoaded = true; renderChats(); $('#wcerr').textContent = '';
    } catch (e) { if (mine === chatLoad) $('#wcerr').textContent = 'Could not load the website chats: ' + (e.message || 'try again.'); }
  };
  $('#wcmore').addEventListener('click', () => { shown += PAGE; renderChats(); });

  // dates and rooms tried on the website's booking form (sql/054). The form asks again at every change, so a visitor's checks
  // for one stay are shown as one line: the latest choice, or the latest one that could not be met if there was one.
  const SAMPLE_SEARCHES = () => {
    const at = (min) => new Date(Date.now() - min * 60e3).toISOString();
    return [{ visitor: 'a', at: at(90), check_in: '2026-10-30', check_out: '2026-11-01', rooms: [{ type: 'Deluxe', qty: 2, free: 1 }], is_full: true },
      { visitor: 'b', at: at(300), check_in: '2026-11-02', check_out: '2026-11-03', rooms: [{ type: 'Standard', qty: 1 }], is_full: false }];
  };
  let searches = [], wsShown = PAGE, searchLoad = 0, searchesLoaded = false;
  const nightCount = (a, b) => Math.round((Date.parse(b) - Date.parse(a)) / 86400000);

  const renderSearches = () => {
    const byStay = new Map();                                     // rows come newest first
    for (const s of searches) {
      const key = s.visitor + '|' + s.check_in + '|' + s.check_out, had = byStay.get(key);
      if (!had) byStay.set(key, { ...s });
      else if (s.is_full && !had.is_full) Object.assign(had, { rooms: s.rooms, is_full: true });   // the time stays that of the latest check
    }
    const list = [...byStay.values()];
    const visitors = new Set(list.map((s) => s.visitor)).size, turned = new Set(list.filter((s) => s.is_full).map((s) => s.visitor)).size;
    $('#wssum').textContent = list.length ? `${plural(visitors, 'visitor', 'visitors')} checked dates. ${turned ? plural(turned, 'was', 'were') + ' told there were not enough rooms.' : 'Nobody was told there were not enough rooms.'}` : '';
    $('#wstable').hidden = !list.length && searchesLoaded;
    $('#wslist').replaceChildren(...list.slice(0, wsShown).map((s) => {
      const n = nightCount(s.check_in, s.check_out), short = (s.rooms || []).filter((r) => r.free != null);
      return h('div', { class: 'tr cols-s', role: 'row' },
        h('div', { role: 'cell' }, `${FD.fmtDay(s.check_in)} to ${FD.fmtDay(s.check_out)} (${plural(n, 'night', 'nights')})`),
        h('div', { role: 'cell' }, (s.rooms || []).map((r) => `${r.qty} × ${r.type}`).join(', ')),
        h('div', { role: 'cell' }, short.length ? h('span', { class: 'pill neg', text: short.map((r) => (r.free ? `${r.type}: only ${r.free} free` : `${r.type}: full`)).join('; ') })
          : h('span', { class: 'pill pos', text: 'Rooms free' })),
        h('div', { role: 'cell', text: ago(s.at) }));
    }));
    if (!list.length && searchesLoaded) $('#wssum').textContent = `Nobody has checked dates on your website in the last ${days} days.`;
    $('#wsmore').hidden = list.length <= wsShown;
  };
  const loadSearches = async () => {
    const mine = ++searchLoad;
    try {
      const rows = LIVE ? await (searchesLoaded ? A.webSearches(days) : A.keepTrying(() => A.webSearches(days))) : SAMPLE_SEARCHES();
      if (mine !== searchLoad) return;
      searches = rows || []; searchesLoaded = true; renderSearches(); $('#wserr').textContent = '';
    } catch (e) { if (mine === searchLoad) $('#wserr').textContent = 'Could not load the dates checked: ' + (e.message || 'try again.'); }
  };
  $('#wsmore').addEventListener('click', () => { wsShown += PAGE; renderSearches(); });

  document.querySelectorAll('[data-days]').forEach((b) => b.addEventListener('click', () => {
    days = Number(b.dataset.days); shown = PAGE; wsShown = PAGE;
    document.querySelectorAll('[data-days]').forEach((x) => x.setAttribute('aria-pressed', String(x === b)));
    load(); loadChats(); loadSearches();
  }));

  paintToggle();
  await Promise.all([load(), loadChats(), loadSearches()]).finally(releaseBoot);
  let last = Date.now();
  window.addEventListener('alejo:data', () => { if (Date.now() - last > 30000) { last = Date.now(); load(); loadChats(); loadSearches(); paintToggle(); } });   // not on every message: the report is a heavier query
})();
