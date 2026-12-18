/* Alejo dashboard: push notifications (sql/062_push_notifications.sql). Once a device has been allowed (the sign-in page asks), they are
   switched on by themselves with everything ticked, until the person turns them off. "Notifications" next to "Change password" (added by
   live.js, which calls AlejoPush.open()) changes the choices or turns them off. */
(function () {
  'use strict';
  const PUBLIC_KEY = 'BFRqWn9p-MLWMgaJ9zuScjkYVZrwITvMhGYPlE6SdO2-GjWmWlEQag1hCDlFjt1GDjkcScj69wSz5rt6vljJPkg';   // public by design
  const supported = () => 'serviceWorker' in navigator && 'PushManager' in window && 'Notification' in window;
  const iPhone = /iPad|iPhone|iPod/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
  const installed = () => navigator.standalone === true || (window.matchMedia && matchMedia('(display-mode: standalone)').matches);
  const keyBytes = (s) => Uint8Array.from(atob(s.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - s.length % 4) % 4)), (c) => c.charCodeAt(0));
  const device = () => {
    const u = navigator.userAgent;
    const os = /iPad|iPhone|iPod/.test(u) ? 'iPhone' : /Android/.test(u) ? 'Android' : /Windows/.test(u) ? 'Windows' : /Mac/.test(u) ? 'Mac' : 'Device';
    return os + ', ' + (/Edg\//.test(u) ? 'Edge' : /Firefox\//.test(u) ? 'Firefox' : /Chrome\//.test(u) ? 'Chrome' : 'Safari');
  };
  const current = async () => {
    const reg = await navigator.serviceWorker.getRegistration('/app/');
    return reg ? reg.pushManager.getSubscription() : null;
  };
  const subscribe = async () => {
    await navigator.serviceWorker.register('/app/sw.js', { scope: '/app/' });
    const reg = await navigator.serviceWorker.ready;
    return (await reg.pushManager.getSubscription())
      || reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: keyBytes(PUBLIC_KEY) });
  };

  const KINDS = [
    ['booking', 'Bookings', 'New bookings, check-ins, check-outs and guests past checkout time.'],
    ['request', 'Guest requests', 'Requests, complaints, emergencies and questions that need a person.'],
    ['chat', 'Website chat', 'A visitor asks for a callback. Managers also hear about questions the chat could not answer.'],
    ['payment', 'Payments', 'A website payment arrives, or money arrives with no booking.'],
  ];

  // what this person chose on this device, kept so that signing out and in again does not tick everything back on
  const recall = (k) => { try { return JSON.parse(localStorage.getItem(k) || 'null'); } catch (e) { return null; } };
  const remember = (k, v) => { try { if (v === null) localStorage.removeItem(k); else localStorage.setItem(k, JSON.stringify(v)); } catch (e) { /* private mode */ } };
  const offKey = () => 'alejo_push_off_' + window.Alejo.hotel().id, KINDKEY = 'alejo_push_kinds';

  // allowed already and not turned off: this device is on without anyone opening the window. Alejo's own admin, who can open every
  // hotel, is left out, or every hotel they looked at would start buzzing their phone.
  async function auto() {
    const A = window.Alejo;
    if (!A || !A.live || !A.me || A.me.role === 'admin' || !supported() || Notification.permission !== 'granted' || recall(offKey())) return;
    const sub = await subscribe();
    if (await A.push.get(sub.endpoint)) return;
    await A.push.save(sub.toJSON(), recall(KINDKEY) || KINDS.map(([k]) => k), device());
  }

  function dialog() {
    const A = window.Alejo;
    const mk = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text) e.textContent = text; return e; };
    const dlg = mk('dialog', 'mdlg'), head = mk('div', 'mhead'), h2 = mk('h2', '', 'Notifications'), close = mk('button', 'btn line small', 'Close'), box = mk('div', 'msec push-box');
    h2.id = 'pusht'; dlg.setAttribute('aria-labelledby', 'pusht'); close.type = 'button';
    head.append(h2, close); dlg.append(head, box);
    close.addEventListener('click', () => dlg.close());
    dlg.addEventListener('close', () => dlg.remove());
    document.body.append(dlg); dlg.showModal();

    const status = mk('p', 'mhint'); status.setAttribute('role', 'status'); status.setAttribute('aria-live', 'polite');
    const say = (t) => { status.textContent = t; };
    const only = (...nodes) => box.replaceChildren(...nodes, status);

    if (!supported()) {
      if (iPhone && !installed()) {
        only(mk('p', '', 'On iPhone and iPad, notifications only work once Alejo is on your Home Screen:'),
          mk('p', 'mhint', '1. In Safari, tap Share, then "Add to Home Screen".  2. Open Alejo from the new icon and sign in.  3. Open Notifications again.'));
      } else only(mk('p', '', 'This browser cannot receive notifications. Try Chrome, Edge, Firefox or Safari.'));
      return;
    }

    const boxes = new Map();
    const list = mk('div', 'push-kinds');
    for (const [k, name, what] of KINDS) {
      const row = mk('label', 'check push-kind'), input = mk('input'), words = mk('span');
      input.type = 'checkbox'; input.checked = true;
      words.append(mk('b', '', name), mk('small', '', what));
      row.append(input, words); list.append(row); boxes.set(k, input);
    }
    const on = mk('button', 'btn', 'Turn on for this device'), test = mk('button', 'btn line', 'Send a test'), off = mk('button', 'btn line', 'Turn off');
    const bar = mk('div', 'push-bar'); on.type = test.type = off.type = 'button'; bar.append(on, test, off);
    test.hidden = off.hidden = true;
    const hotel = A.hotel().name;
    only(mk('p', 'mhint', `For ${hotel}, on this device only. They switch on by themselves once you allow them. You are not told about things you did yourself. They keep arriving until you turn them off or sign out.`), list, bar);

    const state = (isOn) => { on.textContent = isOn ? 'Save choices' : 'Turn on for this device'; test.hidden = off.hidden = !isOn; };
    const busy = async (fn) => {
      on.disabled = test.disabled = off.disabled = true;
      try { await fn(); }
      catch (e) { say(e && e.message ? e.message : 'That did not work. Please try again.'); }
      on.disabled = test.disabled = off.disabled = false;
    };

    busy(async () => {
      const sub = await current();
      const kinds = sub && Notification.permission === 'granted' ? await A.push.get(sub.endpoint) : null;
      if (kinds) { boxes.forEach((input, k) => { input.checked = kinds.includes(k); }); state(true); say('On for this device.'); }
      else if (Notification.permission === 'denied') say('Notifications are blocked for this site. Allow them in your browser’s site settings, then open this again.');
    });

    on.addEventListener('click', () => busy(async () => {
      const kinds = [...boxes].filter(([, input]) => input.checked).map(([k]) => k);
      if (!kinds.length) { say('Choose at least one kind, or use Turn off.'); return; }
      if (await Notification.requestPermission() !== 'granted') { say('Notifications were not allowed. You can change that in your browser’s site settings.'); return; }
      say('Switching on…');
      let sub;
      try { sub = await subscribe(); }
      catch (e) { say('This browser could not register for notifications. Check the internet connection, and that it is not a private window.'); return; }
      const r = await A.push.save(sub.toJSON(), kinds, device());
      if (!r || !r.ok) { say('Alejo could not save this device.'); return; }
      remember(offKey(), null); remember(KINDKEY, kinds);
      state(true); say('On for this device. Send a test to check it.');
    }));
    test.addEventListener('click', () => busy(async () => {
      const sub = await current();
      const r = sub ? await A.push.test(sub.endpoint) : { reason: 'off' };
      say(r.ok ? 'Sent. It should arrive within half a minute.' : r.reason === 'wait' ? 'Wait a minute before another test.' : 'Turn notifications on first.');
    }));
    off.addEventListener('click', () => busy(async () => {
      const sub = await current();
      remember(offKey(), true);                             // stays off: not switched on again by itself
      if (sub) await A.push.off(sub.endpoint);              // this hotel only; the device stays registered for any other hotel
      state(false); say(`Off for ${hotel} on this device.`);
    }));
  }

  if (window.AlejoReady) window.AlejoReady.then((ok) => { if (ok) return auto(); }).catch(() => { /* offline: the next page tries again */ });

  window.AlejoPush = {
    open: dialog,
    // at sign-out this device stops getting anything for this login, at every hotel
    async forget() {
      if (!supported()) return;
      const sub = await current();
      if (!sub) return;
      await window.Alejo.push.forget(sub.endpoint);
      await sub.unsubscribe();
    },
  };
})();
