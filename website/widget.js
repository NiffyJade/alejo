/* Alejo on a hotel's website. One line:
     <script src="https://alejo-nine.vercel.app/widget.js" data-hotel="SLUG" data-booking-form="#bookingForm" defer></script>
   Two things. data-booking-form names the site's own booking form: before the guest pays, it asks Alejo whether the chosen rooms
   are free and stops the form only if they are not. If Alejo cannot be asked, the form works exactly as before.
   And the chat: it asks Alejo whether to show itself; if that fails for any reason, nothing appears and the page is untouched. Everything is
   drawn inside a shadow root, so neither the site's styles nor ours leak into each other. All text is set as text, never as HTML. */
(function () {
  'use strict';
  var me = document.currentScript;
  var HOTEL = me && me.getAttribute('data-hotel');
  var API = (me && me.getAttribute('data-api')) || 'https://uavlejanscnsvjdxfslh.supabase.co/functions/v1/web-guest';
  if (!HOTEL || !window.fetch || !document.body.attachShadow || window.__alejoChat) return;
  window.__alejoChat = true;

  var KEY = 'alejo_chat_' + HOTEL;
  var bookingForm = me.getAttribute('data-booking-form');
  var openChat = null;                                      // set once the chat is on the page
  var token = '';                                           // one browser tab: its own hold never counts against it
  try { token = sessionStorage.getItem('alejo_hold') || ''; } catch (e) { /* private mode */ }
  if (!token) {
    token = Date.now().toString(36) + Math.random().toString(36).slice(2, 12);
    try { sessionStorage.setItem('alejo_hold', token); } catch (e) { /* private mode */ }
  }
  var store = {
    get: function () { try { return JSON.parse(sessionStorage.getItem(KEY)) || []; } catch (e) { return []; } },
    set: function (v) { try { sessionStorage.setItem(KEY, JSON.stringify(v.slice(-30))); } catch (e) { /* private mode */ } },
  };
  var call = function (body) {                              // text/plain keeps it a simple request (no preflight)
    body.hotel = HOTEL;
    return fetch(API, { method: 'POST', headers: { 'content-type': 'text/plain' }, body: JSON.stringify(body) })
      .then(function (r) { return r.json().then(function (j) { j.status = r.status; return j; }); });
  };

  call({ action: 'hello' }).then(function (hello) { if (hello && hello.enabled) build(hello); }).catch(function () {});
  if (bookingForm) guard(bookingForm);

  /* The site's booking form uses these field names: checkIn, checkOut, rooms[] (the room's id) and qty-<id>.
     The warning appears as soon as a full room is chosen, because a bank-transfer guest pays before pressing submit. */
  function guard(selector) {
    var form = document.querySelector(selector);
    if (!form || !form.requestSubmit) return;                 // old browser: leave the form alone
    var note = document.createElement('div'), timer = 0, seq = 0, passed = false, checking = false;
    note.setAttribute('role', 'alert');
    note.setAttribute('data-alejo', 'full');
    note.hidden = true;
    note.style.cssText = 'margin:16px 0;padding:14px 16px;border:2px solid #b3261e;border-radius:10px;background:#fdecea;color:#7a1710;font-weight:600;line-height:1.5';
    var pay = form.querySelector('input[name="paymentMethod"]'), btn = form.querySelector('[type="submit"]');
    var before = (pay && pay.closest('.form-group')) || btn;
    if (before) before.parentNode.insertBefore(note, before); else form.appendChild(note);

    var value = function (name) { var f = form.querySelector('[name="' + name + '"]'); return f ? f.value : ''; };
    var read = function () {
      var rooms = [];
      Array.prototype.forEach.call(form.querySelectorAll('input[name="rooms[]"]:checked'), function (box) {
        var qty = parseInt(value('qty-' + box.value), 10) || 0;
        if (qty > 0) rooms.push({ id: box.value, qty: qty });
      });
      var ci = value('checkIn'), co = value('checkOut');
      return ci && co && co > ci && rooms.length ? { check_in: ci, check_out: co, rooms: rooms } : null;
    };
    var method = function () { var m = form.querySelector('input[name="paymentMethod"]:checked'); return m ? m.value : ''; };
    var ask = function (sel, hold) {                           // any trouble means "go ahead": the website must keep working
      var late = new Promise(function (res) { setTimeout(function () { res(null); }, 6000); });
      var answer = call({ action: 'availability', check_in: sel.check_in, check_out: sel.check_out, rooms: sel.rooms,
        token: token, hold: hold, pay: method(), phone: value('phone') })
        .then(function (r) { return r && r.ok && r.full ? r : null; }).catch(function () { return null; });
      return Promise.race([answer, late]);
    };
    var roomName = function (id) {
      var boxes = form.querySelectorAll('input[name="rooms[]"]'), mine = null, same = 0, i;
      for (i = 0; i < boxes.length; i++) if (boxes[i].value === id) mine = boxes[i];
      if (!mine) return 'A chosen room';
      var name = mine.getAttribute('data-name') || 'Room', price = Number(mine.getAttribute('data-price'));
      for (i = 0; i < boxes.length; i++) if (boxes[i].getAttribute('data-name') === name) same++;
      return name + (same > 1 && price ? ' (₦' + price.toLocaleString('en-US') + ')' : '');
    };
    var day = function (iso) { return new Date(iso + 'T12:00:00').toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short' }); };
    var show = function (r, sel) {
      var full = r ? r.full : [];
      note.hidden = !full.length;
      if (!full.length) { note.textContent = ''; return false; }
      var list = full.map(function (f) { return f.ids.map(roomName).join(' and ') + (f.free ? ' (only ' + f.free + ' free)' : ' (full)'); }).join(', ');
      note.textContent = 'Sorry, not enough rooms for ' + day(sel.check_in) + ' to ' + day(sel.check_out) + ': ' + list +
        '. Please change the room or the dates, and do not pay yet.';
      if (openChat) {
        var help = document.createElement('button');
        help.type = 'button';                                   // never submits the booking form
        help.textContent = 'Chat with our receptionist';
        help.style.cssText = 'display:block;margin-top:12px;border:0;border-radius:999px;background:#14152b;color:#fff;font:600 15px/1.2 inherit;font-family:inherit;padding:12px 18px;cursor:pointer';
        var question = 'Which rooms are free from ' + day(sel.check_in) + ' to ' + day(sel.check_out) + ' ' + sel.check_out.slice(0, 4) + '?';
        help.addEventListener('click', function () { openChat(question); });
        note.appendChild(help);
      } else if (r.phone) note.appendChild(document.createTextNode(' Need help? Call ' + r.phone + '.'));
      return true;
    };
    // A bank-transfer guest sees the account number as soon as they choose that method, so their rooms are held from then on.
    // Anyone else is only checked while choosing, and held when they press submit.
    var last = '';
    var later = function () {
      clearTimeout(timer);
      timer = setTimeout(function () {
        var sel = read(), hold = method() === 'bank_transfer';
        var key = sel ? JSON.stringify([sel, hold, hold && value('phone')]) : '';
        if (key === last) return;
        last = key;
        var mine = ++seq;
        if (!sel) { show(null); return; }
        ask(sel, hold).then(function (r) { if (mine === seq) { show(r, sel); if (!r) last = ''; } });
      }, 400);
    };
    form.addEventListener('change', later);
    form.addEventListener('input', later);

    // runs before the site's own submit code; lets the submit through again once the rooms are known to be free
    document.addEventListener('submit', function (e) {
      if (e.target !== form) return;
      if (passed) { passed = false; return; }
      var sel = read();
      if (!sel) return;                                        // the site's own checks deal with a half-filled form
      e.preventDefault();
      e.stopPropagation();
      if (checking) return;
      checking = true;
      clearTimeout(timer); seq++; last = '';                   // a late "only looking" check must not undo the hold
      var button = e.submitter || btn;
      if (button) button.disabled = true;
      ask(sel, true).then(function (r) {
        checking = false;
        if (button) button.disabled = false;
        if (show(r, sel)) { note.scrollIntoView({ block: 'center' }); return; }
        passed = true;
        form.requestSubmit(button || undefined);
        passed = false;
      });
    }, true);
  }

  function el(tag, attrs, kids) {
    var e = document.createElement(tag), k;
    for (k in attrs || {}) { if (k === 'text') e.textContent = attrs[k]; else if (attrs[k] != null && attrs[k] !== false) e.setAttribute(k, attrs[k]); }
    (kids || []).forEach(function (c) { if (c) e.appendChild(c); });
    return e;
  }
  var CSS = ':host{all:initial}*{box-sizing:border-box;font-family:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}[hidden]{display:none!important}' +
    '.open{position:fixed;right:16px;bottom:16px;z-index:2147483000;border:0;border-radius:999px;background:#14152b;color:#fff;font-size:15px;font-weight:600;padding:14px 20px;cursor:pointer;box-shadow:0 8px 24px rgba(0,0,0,.28)}' +
    '.open i{display:inline-block;width:8px;height:8px;border-radius:50%;background:#16a34a;margin-right:8px}' +
    '.box{position:fixed;right:16px;bottom:16px;z-index:2147483001;width:360px;height:520px;max-width:calc(100vw - 24px);max-height:calc(100vh - 32px);max-height:calc(100dvh - 32px);display:flex;flex-direction:column;background:#fff;color:#14152b;border-radius:18px;box-shadow:0 18px 50px rgba(0,0,0,.3);overflow:hidden;font-size:14px;line-height:1.45}' +
    '.head{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:14px 16px;background:#14152b;color:#fff}.head b{font-size:15px;display:block}.head small{color:#c9cbe0;font-size:12px}' +
    '.x{border:0;background:transparent;color:#fff;font-size:22px;line-height:1;cursor:pointer;padding:4px 8px}' +
    '.log{flex:1;overflow-y:auto;padding:14px;display:flex;flex-direction:column;gap:8px;background:#f3f5fa}' +
    '.m{max-width:85%;padding:9px 12px;border-radius:14px;white-space:pre-wrap;overflow-wrap:anywhere}.a{align-self:flex-start;background:#fff;border:1px solid #e3e6ef}.u{align-self:flex-end;background:#14152b;color:#fff}' +
    '.act{align-self:flex-start;display:inline-block;background:#d6f26b;color:#14152b;font-weight:600;text-decoration:none;border:0;border-radius:999px;padding:9px 14px;font-size:14px;cursor:pointer}' +
    '.card{align-self:stretch;background:#fff;border:1px solid #e3e6ef;border-radius:14px;padding:12px;display:flex;flex-direction:column;gap:8px}' +
    'input,textarea{width:100%;border:1px solid #cfd3e0;border-radius:10px;padding:10px;font-size:16px;color:#14152b;background:#fff}textarea{resize:vertical;min-height:56px}' +
    '.send{border:0;border-radius:10px;background:#14152b;color:#fff;font-weight:600;padding:10px 16px;font-size:14px;cursor:pointer}.send:disabled{opacity:.5;cursor:default}' +
    '.saved{padding:7px 12px 0;border-top:1px solid #e3e6ef;background:#fff;font-size:11px;color:#5a5f7a;text-align:center}' +
    '.bar{display:flex;gap:8px;padding:7px 10px 10px;background:#fff}.bar input{flex:1}' +
    '.foot{display:flex;justify-content:space-between;gap:8px;padding:0 12px 10px;background:#fff;font-size:12px;color:#5a5f7a}.foot button,.foot a{border:0;background:none;padding:0;color:#2447c7;font-size:12px;cursor:pointer;text-decoration:underline}' +
    '.pics{align-self:stretch;flex:none;display:grid;grid-template-columns:1fr 1fr;gap:6px}.pics a{position:relative;display:block;aspect-ratio:4/3;border-radius:12px;overflow:hidden;background:#e3e6ef}.pics a:only-child{grid-column:1/-1}' +
    '.pics img{display:block;width:100%;height:100%;object-fit:cover}.pics span{position:absolute;left:0;right:0;bottom:0;padding:3px 8px;background:rgba(20,21,43,.78);color:#fff;font-size:11px}' +
    ':focus-visible{outline:3px solid #2447c7;outline-offset:2px}@media(max-width:480px){.box{right:8px;left:8px;bottom:8px;width:auto;max-width:none;height:min(560px,calc(100dvh - 16px))}}';

  function build(hello) {
    var history = store.get(), busy = false, lastQuestion = '';
    var host = el('div', { id: 'alejo-chat' });
    var root = host.attachShadow({ mode: 'open' });
    var opener = el('button', { class: 'open', type: 'button', 'aria-expanded': 'false' }, [el('i'), document.createTextNode('Chat with us')]);
    var log = el('div', { class: 'log', role: 'log', 'aria-live': 'polite' });
    var input = el('input', { type: 'text', maxlength: '500', 'aria-label': 'Your message', placeholder: 'Ask about rooms, prices, times…', autocomplete: 'off' });
    var send = el('button', { class: 'send', type: 'submit', text: 'Send' });
    var form = el('form', { class: 'bar' }, [input, send]);
    var close = el('button', { class: 'x', type: 'button', 'aria-label': 'Close chat', text: '×' });
    var callBack = el('button', { type: 'button', text: 'Ask for a call back' });
    var foot = el('div', { class: 'foot' }, [callBack, hello.phone ? el('a', { href: 'tel:' + String(hello.phone).replace(/[^\d+]/g, ''), text: 'Call ' + hello.phone }) : null]);
    var saved = el('div', { class: 'saved', text: 'The hotel can read this chat. It is kept for 30 days.' });
    var box = el('div', { class: 'box', role: 'dialog', 'aria-label': 'Chat with ' + hello.name }, [
      el('div', { class: 'head' }, [el('div', {}, [el('b', { text: hello.name }), el('small', { text: 'Receptionist chat, answers by AI' })]), close]), log, saved, form, foot]);
    box.hidden = true;
    root.appendChild(el('style', { text: CSS }));
    root.appendChild(opener); root.appendChild(box);
    document.body.appendChild(host);

    var down = function () { log.scrollTop = log.scrollHeight; };
    var bubble = function (who, text) { log.appendChild(el('div', { class: 'm ' + (who === 'user' ? 'u' : 'a'), text: text })); down(); };
    var say = function (who, text) { bubble(who, text); history.push({ role: who, content: text }); store.set(history); };
    var bookLink = function (url) {
      var here = bookingForm && document.querySelector(bookingForm);
      if (here) {                                             // already on the booking page: do not reload and lose what they typed
        var back = el('button', { class: 'act', type: 'button', text: 'Back to the booking form' });
        back.addEventListener('click', function () { show(false); here.scrollIntoView({ block: 'start' }); });
        log.appendChild(back); down(); return;
      }
      if (!/^https:\/\//.test(url || '')) return;
      log.appendChild(el('a', { class: 'act', href: url, text: 'Book a room' })); down();
    };
    var pictures = function (list) {                          // tap one to see it full size
      var safe = (list || []).filter(function (p) { return p && /^https:\/\//.test(p.url || ''); }).slice(0, 10);
      if (!safe.length) return;
      var mixed = safe.some(function (p) { return p.name !== safe[0].name; });
      log.appendChild(el('div', { class: 'pics' }, safe.map(function (p) {
        return el('a', { href: p.url, target: '_blank', rel: 'noopener' }, [el('img', { src: p.url, alt: p.name || 'Photo' }), mixed ? el('span', { text: p.name }) : null]);
      })));
      down();
    };
    var contactCard = function (question, kind) {
      var old = log.querySelector('.card'); if (old) old.remove();
      var name = el('input', { type: 'text', maxlength: '80', placeholder: 'Your name', 'aria-label': 'Your name', autocomplete: 'name', required: 'required' });
      var phone = el('input', { type: 'tel', maxlength: '30', placeholder: 'Phone number', 'aria-label': 'Phone number', autocomplete: 'tel', required: 'required' });
      var note = el('textarea', { maxlength: '500', 'aria-label': 'Your message', placeholder: 'What should we call you about?', required: 'required' });
      note.value = question || '';
      var go = el('button', { class: 'send', type: 'submit', text: 'Send to the front desk' });
      var status = el('div', { role: 'status' });
      var card = el('form', { class: 'card' }, [name, phone, note, go, status]);
      card.addEventListener('submit', function (e) {
        e.preventDefault(); go.disabled = true; status.textContent = 'Sending…';
        call({ action: 'contact', name: name.value, phone: phone.value, question: note.value, kind: kind || 'question' }).then(function (r) {
          if (!r.ok) { status.textContent = r.error || 'That did not send. Please try again.'; go.disabled = false; return; }
          card.remove(); say('assistant', 'Thank you. The front desk has your message and will call you on ' + phone.value + '.');
        }).catch(function () { status.textContent = 'No connection. Please try again.'; go.disabled = false; });
      });
      log.appendChild(card); down();
    };

    var greet = 'Hello, welcome to ' + hello.name + '. Ask me about rooms, prices, check-in times or anything else about your stay.' +
      (hello.photos ? ' You can also ask to see pictures.' : '');
    bubble('assistant', greet);
    history.forEach(function (m) { bubble(m.role, m.content); });

    var show = function (on) {
      box.hidden = !on; opener.hidden = on; opener.setAttribute('aria-expanded', String(on));
      if (on) { down(); input.focus(); } else opener.focus();
    };
    opener.addEventListener('click', function () { show(true); });
    close.addEventListener('click', function () { show(false); });
    box.addEventListener('keydown', function (e) { if (e.key === 'Escape') show(false); });
    callBack.addEventListener('click', function () { contactCard(lastQuestion, 'request'); });

    form.addEventListener('submit', function (e) {
      e.preventDefault();
      var text = input.value.trim();
      if (!text || busy) return;
      var before = history.slice(-6);
      busy = true; send.disabled = true; input.value = ''; lastQuestion = text;
      say('user', text);
      var typing = el('div', { class: 'm a', text: 'Typing…' }); log.appendChild(typing); down();
      var done = function () { typing.remove(); busy = false; send.disabled = false; };
      // convo keeps one chat's messages together; sending it is what lets Alejo save them, so it goes with the notice above
      call({ action: 'chat', message: text, history: before, token: token, convo: token }).then(function (r) {
        done();
        if (!r.reply) { bubble('assistant', r.error || 'Sorry, that did not work. Please try again.'); return; }
        say('assistant', r.reply);
        pictures(r.photos);
        if (r.book) bookLink(r.booking_url || hello.booking_url);
        if (r.ask_contact) contactCard(text, r.kind);
      }).catch(function () { done(); bubble('assistant', 'No connection. Please try again' + (hello.phone ? ', or call us on ' + hello.phone : '') + '.'); });
    });

    openChat = function (question) {                          // from the booking form's "full" message: open and ask for them
      show(true);
      if (question && !busy) { input.value = question; form.requestSubmit(); }
    };
  }
})();
