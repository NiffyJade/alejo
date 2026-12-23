// Tests the pure parts of supabase/functions/whatsapp-webhook: reading Meta's call, checking its signature, and wording the reply.
// Run: node execution/test_whatsapp_webhook.js
const fs = require('fs'), path = require('path'), assert = require('assert'), crypto = require('crypto');
const read = (slug) => fs.readFileSync(path.join(__dirname, '..', 'supabase', 'functions', slug, 'index.ts'), 'utf8').replace(/\r\n/g, '\n');   // Windows may store either line ending
const wa = read('whatsapp-webhook'), web = read('web-guest');
const block = (src, a, b) => src.split(a)[1].split(b)[0];
const brain = block(wa, '// ---- pure:start', '// ---- pure:end'), webBrain = block(web, '// ---- pure:start', '// ---- pure:end');
const mine = block(wa, '// ---- wa:start', '// ---- wa:end');
const F = new Function(brain.replace(/^[^\n]*\n/, '') + mine.replace(/^[^\n]*\n/, '') + '; return { signatureOk, hmacHex, sameText, incoming, textOf, forWhatsApp, historyFrom, phoneOf, decide, BOOK_HINT, availabilityText, qtyIn, wantsBook, nameIn, plainName, confirmsTyped, cancelsTyped, looksLikeQuestion, roomIdFor, quote, summaryText, buttonsMessage, orderRef, paymentRequest, buttonOf, MENU_BUTTONS, menuIntent, roomsLine, myBookingText, checkInText, checkOutText, ratingText, langOf, W, T, pidginPrice };')();
let n = 0;
const test = async (name, fn) => { await fn(); n++; console.log('ok', name); };

(async () => {
  await test('the AI part is the same code as the website chat (copy it again if this fails)', () => {
    assert.strictEqual(brain, webBrain);
  });

  const secret = 'app-secret-for-test';
  const sign = (body) => 'sha256=' + crypto.createHmac('sha256', secret).update(body).digest('hex');
  await test('a call signed with the app secret is accepted, anything else is not', async () => {
    const body = JSON.stringify({ hello: 'wörld ✓' }), bytes = new Uint8Array(Buffer.from(body, 'utf8'));
    assert.strictEqual(await F.signatureOk(secret, sign(body), bytes), true);
    assert.strictEqual(await F.signatureOk(secret, sign(body), body), true, 'text or bytes give the same sum');
    assert.strictEqual(await F.signatureOk(secret, sign(body + ' '), bytes), false, 'body changed');
    assert.strictEqual(await F.signatureOk('other-secret', sign(body), bytes), false, 'wrong secret');
    assert.strictEqual(await F.signatureOk(secret, null, bytes), false, 'no header');
    assert.strictEqual(await F.signatureOk(secret, 'sha256=abc', bytes), false, 'short sum');
    assert.strictEqual(await F.signatureOk(secret, sign(body).replace('sha256=', ''), bytes), false, 'no prefix');
    assert.strictEqual(await F.signatureOk('', sign(body), bytes), false, 'no secret set means nothing is trusted');
  });

  const call = (messages, extra) => ({ object: 'whatsapp_business_account', entry: [{ id: 'W1', changes: [Object.assign({ field: 'messages', value: Object.assign({
    messaging_product: 'whatsapp', metadata: { display_phone_number: '2348113619396', phone_number_id: '1548644234995868' },
    contacts: [{ profile: { name: 'Ada Obi' }, wa_id: '2348012345678' }], messages }, extra) })] }] });
  await test('a typed message is read with the number it came to, the guest\'s number and name', () => {
    const got = F.incoming(call([{ from: '2348012345678', id: 'wamid.A', timestamp: '1', type: 'text', text: { body: '  How much is the studio?  ' } }]));
    assert.deepStrictEqual(got, [{ numberId: '1548644234995868', from: '2348012345678', name: 'Ada Obi', id: 'wamid.A', type: 'text', text: 'How much is the studio?', button: '' }]);
  });
  await test('a tapped button or list row counts as what the guest said', () => {
    const got = F.incoming(call([
      { from: '2348012345678', id: 'wamid.B', type: 'interactive', interactive: { type: 'button_reply', button_reply: { id: 'x', title: 'Check availability' } } },
      { from: '2348012345678', id: 'wamid.C', type: 'interactive', interactive: { type: 'list_reply', list_reply: { id: 'y', title: 'Studio Room' } } },
      { from: '2348012345678', id: 'wamid.D', type: 'button', button: { text: 'Yes' } }]));
    assert.deepStrictEqual(got.map((x) => x.text), ['Check availability', 'Studio Room', 'Yes']);
    assert.deepStrictEqual(got.map((x) => x.button), ['x', 'y', ''], 'the id of a tapped button or row, so our own buttons can be told apart from words');
  });
  await test('a picture or voice note has no text but is still reported, so the guest gets a reply', () => {
    const got = F.incoming(call([{ from: '2348012345678', id: 'wamid.E', type: 'audio', audio: { id: '1' } }]));
    assert.strictEqual(got.length, 1);
    assert.strictEqual(got[0].text, '');
    assert.strictEqual(got[0].type, 'audio');
  });
  await test('delivery receipts and malformed calls give nothing', () => {
    assert.deepStrictEqual(F.incoming(call(undefined, { statuses: [{ id: 'wamid.A', status: 'delivered' }], messages: undefined })), []);
    assert.deepStrictEqual(F.incoming(null), []);
    assert.deepStrictEqual(F.incoming({}), []);
    assert.deepStrictEqual(F.incoming({ entry: [{ changes: [{ value: { messages: [{ id: 'x' }, null, { from: '12', id: 'y', type: 'text', text: { body: 'hi' } }] } }] }] }), [], 'no sender, or a number that is too short');
  });
  await test('two messages in one call come out in order', () => {
    const got = F.incoming(call([{ from: '2348012345678', id: '1', type: 'text', text: { body: 'a' } }, { from: '2348012345678', id: '2', type: 'text', text: { body: 'b' } }]));
    assert.deepStrictEqual(got.map((x) => x.text), ['a', 'b']);
  });
  await test('an over-long message is cut at 500 characters', () => {
    assert.strictEqual(F.incoming(call([{ from: '2348012345678', id: '1', type: 'text', text: { body: 'x'.repeat(900) } }]))[0].text.length, 500);
  });

  await test('a number is shown with a plus', () => { assert.strictEqual(F.phoneOf('2348012345678'), '+2348012345678'); });

  const url = 'https://deerockethotel.com.ng/booking';
  await test('the website\'s "use the button" line becomes a booking link', () => {
    const said = { reply: 'Free Tue 22 Dec:\n• Studio: ₦30,750' + F.BOOK_HINT, ask_contact: false, kind: 'question', book: true };
    const t = F.forWhatsApp(said, url);
    assert.ok(!/button/.test(t), t);
    assert.ok(t.includes('Free Tue 22 Dec') && t.includes(url), t);
    assert.strictEqual(F.forWhatsApp(said, ''), 'Free Tue 22 Dec:\n• Studio: ₦30,750', 'no booking page, no link');
  });
  await test('"leave your name and number" is not asked: we have the number', () => {
    const said = { reply: 'I cannot confirm that. Leave your name and number and the team will get back to you.', ask_contact: true, kind: 'request', book: false };
    const t = F.forWhatsApp(said, url);
    assert.ok(!/Leave your name/i.test(t) && /front desk/.test(t) && t.startsWith('I cannot confirm that.'), t);
    const noInfo = F.decide(null, { today: '2026-12-07', phone: '0800 111', availability: null, photos: [], pictures: [], message: 'hi' });
    assert.ok(!/Leave your name/i.test(F.forWhatsApp(noInfo, url)), F.forWhatsApp(noInfo, url));
    assert.ok(/0800 111/.test(F.forWhatsApp(noInfo, url)), 'the hotel phone stays');
  });
  await test('an emergency says the front desk will call, and never adds a booking link', () => {
    const said = F.decide({ kind: 'emergency', can_answer: false, notify_staff: true }, { today: '2026-12-07', phone: '0800 111', availability: null, photos: [], pictures: [], message: 'fire' });
    const t = F.forWhatsApp(Object.assign({}, said, { book: true }), url);
    assert.ok(/112/.test(t) && /call you on this number/.test(t) && !t.includes(url), t);
  });
  await test('a plain answer is sent as it is', () => {
    assert.strictEqual(F.forWhatsApp({ reply: 'Check-in is from 2:00 PM.', ask_contact: false, kind: 'question', book: false }, url), 'Check-in is from 2:00 PM.');
  });
  await test('a very long reply is kept under WhatsApp\'s limit', () => {
    assert.ok(F.forWhatsApp({ reply: 'a'.repeat(9000), ask_contact: false, kind: 'question', book: false }, url).length <= 3800);
  });

  await test('the chat history is the last turns from the last six hours, oldest first, as user and assistant', () => {
    const now = Date.parse('2026-12-22T12:00:00Z');
    const rows = [
      { direction: 'in', body: 'very old', at: '2026-12-21T09:00:00Z' },
      { direction: 'in', body: 'how much is the studio', at: '2026-12-22T11:00:00Z' },
      { direction: 'out', body: 'Studio is ₦30,750 a night.', at: '2026-12-22T11:00:05Z' }];
    assert.deepStrictEqual(F.historyFrom(rows, now), [{ role: 'user', content: 'how much is the studio' }, { role: 'assistant', content: 'Studio is ₦30,750 a night.' }]);
    assert.deepStrictEqual(F.historyFrom(null, now), []);
  });

  // ---- booking and paying here
  await test('how many rooms the guest asked for', () => {
    const q = F.qtyIn;
    assert.strictEqual(q('book 2 rooms for the 25th'), 2); assert.strictEqual(q('Two studio rooms please'), 2); assert.strictEqual(q('I need 3 deluxe rooms'), 3);
    assert.strictEqual(q('book a studio'), null); assert.strictEqual(q('book the studio for 3 nights'), null, 'nights are not rooms');
    assert.strictEqual(q('book the 2 bed apartment'), null, 'a room\'s own name is not a count'); assert.strictEqual(q('1 bed apartment'), null);
    assert.strictEqual(q('book 25 rooms'), null, 'more than ten is not a normal booking'); assert.strictEqual(q('24 to 26 Dec'), null);
  });
  await test('who wants to book', () => {
    const w = F.wantsBook;
    for (const t of ['Book standard room', 'I want to book it', 'can I reserve a room', 'I would like to stay on the 25th', "I'll take the studio", 'i need a room tonight']) assert.ok(w(t), t);
    for (const t of ['How much is the studio?', 'Is the studio free tomorrow?', 'I want to cancel my booking', 'what time is checkout', 'my booking reference please']) assert.ok(!w(t), t);
  });
  await test('the name on the booking can be said in words', () => {
    assert.strictEqual(F.nameIn('my name is ada obi'), 'Ada Obi'); assert.strictEqual(F.nameIn('My name is Tunde Bakare please'), 'Tunde Bakare');
    assert.strictEqual(F.nameIn("name: O'Neil Adewale"), "O'Neil Adewale"); assert.strictEqual(F.nameIn('book the studio'), null); assert.strictEqual(F.nameIn('call me 24 dec'), null);
  });
  await test('a bare name is taken as the answer to "what name?", nothing else is', () => {
    assert.strictEqual(F.plainName('ada obi'), 'Ada Obi'); assert.strictEqual(F.plainName('Tunde  Bakare'), 'Tunde Bakare');
    assert.strictEqual(F.plainName("O'Neil Adewale"), "O'Neil Adewale"); assert.strictEqual(F.plainName('Mary-Jane Okoro.'), 'Mary-Jane Okoro');
    assert.strictEqual(F.plainName('Chidinma'), 'Chidinma'); assert.strictEqual(F.plainName('Ọlá Adéyẹmí'), 'Ọlá Adéyẹmí');
    for (const t of ['yes', 'No', 'ok', 'hello', 'thanks', 'cancel', 'change', 'studio', 'deluxe room', 'how much is it?', 'what is the price', '24 to 26 dec', 'tomorrow', 'ada@mail.com', 'http://x.com', '', 'a b c d e f', 'I want 2 rooms', 'can I pay later']) assert.strictEqual(F.plainName(t), null, t);
  });
  await test('the menu: buttons, and the exact words that mean the same', () => {
    assert.deepStrictEqual(F.MENU_BUTTONS.map((b) => b[0]), ['wa_mybooking', 'wa_checkin', 'wa_checkout']);
    assert.ok(F.MENU_BUTTONS.every((b) => b[1].length <= 20));
    assert.strictEqual(F.menuIntent('anything', 'wa_checkin'), 'checkin');
    for (const t of ['my booking', 'My Booking', 'what is my booking id?', "what's my booking reference", 'booking id', 'show my reservation', 'check my booking', 'my bookings']) assert.strictEqual(F.menuIntent(t), 'mybooking', t);
    for (const t of ['check in', 'Check-in', 'check in please', 'check me in', 'I want to check in', 'I have arrived', "i'm here"]) assert.strictEqual(F.menuIntent(t), 'checkin', t);
    for (const t of ['check out', 'Checkout', 'check me out', 'I want to check out', "I'm leaving"]) assert.strictEqual(F.menuIntent(t), 'checkout', t);
    for (const t of ['hi', 'Hello!', 'hey', 'good morning', 'menu', 'help']) assert.strictEqual(F.menuIntent(t), 'hello', t);
    for (const t of ['what time is check in?', 'can I check in early', 'how do I check out', 'is the booking id on my receipt?', 'hi, do you have a studio on 24 dec?', 'I want to book a room', 'stay', 'what is the booking page', 'yes', '']) assert.strictEqual(F.menuIntent(t), null, t);
  });
  await test('my booking, check in and check out say what happened, and the stay code only on check-in', () => {
    const labels = { studio: 'Studio Apartment' };
    const stay = { check_in: '2026-12-24', check_out: '2026-12-26', status: 'booked', guest_name: 'Ada Obi', rooms: [{ room_type: 'Studio', room_number: null, ref: '0F79E031', status: 'booked' }] };
    assert.strictEqual(F.roomsLine([{ room_type: 'Studio', room_number: '12' }, { room_type: 'Studio', room_number: '14' }], labels), '2 × Studio Apartment (rooms 12, 14)');
    assert.strictEqual(F.roomsLine(stay.rooms, labels), 'Studio Apartment');
    const mine = F.myBookingText([stay], labels);
    assert.ok(mine.includes('Reference: 0F79E031') && mine.includes('Studio Apartment') && mine.includes('Thu 24 Dec to Sat 26 Dec (2 nights)') && mine.includes('Status: Booked') && mine.includes('tap Check in'), mine);
    assert.ok(!/\d{6}/.test(mine), 'no stay code in My booking');
    assert.ok(F.myBookingText([], labels).startsWith('I cannot see an upcoming booking'));
    const pick = { ...stay, status: 'booked', codes: [{ room_number: null, room_type: 'Studio', code: '482913' }] };
    const inText = F.checkInText({ picked: pick, reason: null }, labels, { name: 'Dee', password: 'pw123' });
    assert.ok(inText.includes("You're checked in") && inText.includes('Your private stay code: 482913') && inText.includes('Wi-Fi: Dee / pw123') && inText.includes('room number will be confirmed'), inText);
    assert.ok(F.checkInText({ picked: { ...pick, rooms: [{ room_type: 'Studio', room_number: '12' }] }, reason: 'already_in' }, labels).includes('You are already checked in.'));
    const two = F.checkInText({ picked: { ...pick, codes: [{ room_number: '12', code: '111111' }, { room_number: '14', code: '222222' }] }, reason: null }, labels);
    assert.ok(two.includes('Room 12: 111111') && two.includes('Room 14: 222222'), two);
    assert.ok(F.checkInText({ picked: pick, reason: 'too_early' }, labels).startsWith('Check-in opens on Thu 24 Dec'));
    assert.ok(!/\d{6}/.test(F.checkInText({ picked: pick, reason: 'too_early' }, labels)), 'no code before the day');
    assert.ok(F.checkInText({ picked: null, reason: 'none' }, labels).includes('could not find a booking'));
    assert.ok(F.checkOutText({ picked: stay, reason: null }).startsWith('Thank you for staying with us, Ada!'));
    assert.ok(F.checkOutText({ picked: stay, reason: 'early' }).includes('runs until Sat 26 Dec') && F.checkOutText({ picked: stay, reason: 'early' }).includes('front desk'));
    assert.ok(F.checkOutText({ picked: stay, reason: 'not_checked_in' }).includes('not checked in'));
    assert.ok(F.checkOutText({ picked: null, reason: 'none' }).includes('cannot find a stay in progress'));
  });
  await test('the guest\'s language: Pidgin when they write it, English when they ask, and it sticks', () => {
    assert.strictEqual(F.langOf('Abeg how much be the studio?', []), 'pcm');
    assert.strictEqual(F.langOf('wetin be the price', []), 'pcm'); assert.strictEqual(F.langOf('I wan book room', []), 'pcm'); assert.strictEqual(F.langOf('how far', []), 'pcm');
    assert.strictEqual(F.langOf('How much is the studio?', []), 'en'); assert.strictEqual(F.langOf('Do you have a studio on 24 Dec?', []), 'en');
    assert.strictEqual(F.langOf('Confirm and pay', ['abeg check am for me', 'hello']), 'pcm', 'a button tap keeps the language of the chat');
    assert.strictEqual(F.langOf('english please', ['abeg abeg']), 'en'); assert.strictEqual(F.langOf('ok', ['english please', 'abeg']), 'en', 'the newest explicit wish wins');
    assert.strictEqual(F.langOf('pidgin', []), 'pcm');
    assert.strictEqual(F.langOf('ok', ['a', 'b', 'c', 'd', 'e', 'abeg']), 'en', 'only the last few messages count');
    assert.strictEqual(F.langOf('', undefined), 'en');
    for (const w of ['The dey of the week', 'una is spanish', 'tuna and chips']) F.langOf(w, []);   // must not throw
  });
  await test('Pidgin has every message English has, and facts are never changed', () => {
    assert.deepStrictEqual(Object.keys(F.W.pcm).sort(), Object.keys(F.W.en).sort());
    assert.strictEqual(F.T('xx', 'cancelled'), F.W.en.cancelled, 'an unknown language is English');
    for (const k of Object.keys(F.W.en)) {
      const f = F.W.en[k], g = F.W.pcm[k];
      assert.strictEqual(typeof f, typeof g, k);
      if (typeof f === 'function') {
        const args = ['Studio Apartment', 'Thu 24 Dec', 'Sat 26 Dec', 'Ada', 3].slice(0, f.length || 1);
        const a = f(...args), b = g(...args);
        assert.ok(typeof a === 'string' && typeof b === 'string' && a !== b, k);
        for (const x of args) if (typeof x === 'string' && a.includes(x)) assert.ok(b.includes(x), k + ' keeps ' + x);
      } else assert.notStrictEqual(f, g, k + ' is worded differently');
    }
    assert.ok(F.T('pcm', 'tapToPay', '₦61,500', 'https://x.test/pay').includes('₦61,500') && F.T('pcm', 'tapToPay', '₦61,500', 'https://x.test/pay').includes('https://x.test/pay'));
    assert.ok(F.T('pcm', 'greet', 'Dee Rocket Hotel', true).includes('Dee Rocket Hotel'));
  });
  await test('the price replies come out in Pidgin too', () => {
    assert.strictEqual(F.pidginPrice('Studio Apartment is ₦30,750 a night. Tell me your dates and I will check which rooms are free.'), 'Studio Apartment na ₦30,750 per night. Tell me your dates make I check which rooms dey free.');
    assert.strictEqual(F.pidginPrice('Here are our rooms:\n• Studio Apartment: ₦30,750 a night\n• Delad Deluxe: ₦41,750 a night\nTell me your dates and I will check which rooms are free.'),
      'Na our rooms be these:\n• Studio Apartment: ₦30,750 per night\n• Delad Deluxe: ₦41,750 per night\nTell me your dates make I check which rooms dey free.');
  });
  await test('Pidgin menu texts say the same things', () => {
    const labels = { studio: 'Studio Apartment' };
    const stay = { check_in: '2026-12-24', check_out: '2026-12-26', status: 'booked', guest_name: 'Ada Obi', rooms: [{ room_type: 'Studio', room_number: null, ref: '0F79E031', status: 'booked' }] };
    const mine = F.myBookingText([stay], labels, 'pcm');
    assert.ok(mine.includes('Reference: 0F79E031') && mine.includes('Thu 24 Dec to Sat 26 Dec (2 nights)') && mine.includes('make I send your private stay code'), mine);
    assert.ok(F.myBookingText([], labels, 'pcm').startsWith('I no see any booking'));
    const pick = { ...stay, codes: [{ room_number: null, room_type: 'Studio', code: '482913' }] };
    const inn = F.checkInText({ picked: pick, reason: null }, labels, { name: 'Dee', password: 'pw' }, 'pcm');
    assert.ok(inn.includes('You don check in') && inn.includes('Your private stay code: 482913') && inn.includes('Wi-Fi: Dee / pw'), inn);
    assert.ok(F.checkInText({ picked: pick, reason: 'too_early' }, labels, null, 'pcm').startsWith('Check-in go open on Thu 24 Dec'));
    assert.ok(F.checkOutText({ picked: stay, reason: null }, 'pcm').startsWith('Thank you for staying with us, Ada!') && F.checkOutText({ picked: stay, reason: 'early' }, 'pcm').includes('reach Sat 26 Dec'));
    assert.ok(F.summaryText({ label: 'Studio Apartment', qty: 2, ci: '2026-12-24', co: '2026-12-26', nights: 2, total: 123000, name: 'Ada Obi', lang: 'pcm' }).includes('Name for the booking: Ada Obi'));
    assert.ok(F.forWhatsApp({ reply: 'Hi', book: true, kind: 'question' }, '', true, 'pcm').includes('I go send you secure payment link'));
    assert.ok(F.forWhatsApp({ reply: 'Hi', book: true, kind: 'question' }, '', true).includes('I will send a secure payment link'));
    assert.ok(F.forWhatsApp({ reply: 'No idea. Leave your name and number so staff call you.', ask_contact: true, kind: 'question' }, '', false, 'pcm').includes('dem go reply you here'));
  });
  await test('a rating tap is answered in the guest\'s words', () => {
    const ok = (rating, previous) => ({ ok: true, rating, previous, guest_name: 'Ada Obi' });
    assert.ok(F.ratingText(ok(5, null), 'en').startsWith('Thank you, Ada! 🙏 I\'m glad'));
    assert.ok(F.ratingText(ok(3, null), 'en').includes('I have let our manager know'));
    assert.ok(F.ratingText(ok(1, null), 'en').includes('someone will reach out to you here'));
    assert.strictEqual(F.ratingText(ok(5, 5), 'en'), 'Thanks, Ada! Your rating of 5 out of 5 is saved.');
    assert.ok(F.ratingText(ok(1, null), 'pcm').includes('somebody go reach you here') && F.ratingText(ok(5, 5), 'pcm').includes('don save'));
    assert.ok(F.ratingText({ ok: false, reason: 'not_yours' }, 'en').includes('could not match') && F.ratingText({ ok: false, reason: 'weird' }, 'pcm').includes('no fit save'));
  });
  await test('a tap on a template\'s button reaches us as the button\'s payload', () => {
    const payload = { entry: [{ changes: [{ value: { metadata: { phone_number_id: '111' }, contacts: [{ wa_id: '2348031112222', profile: { name: 'Ada' } }],
      messages: [{ from: '2348031112222', id: 'wamid.1', type: 'button', button: { payload: 'wa_rate_5:0f79e031-2f25-4e21-a3ed-009b5d93411c', text: 'Great' } }] } }] }] };
    const [m] = F.incoming(payload);
    assert.strictEqual(m.button, 'wa_rate_5:0f79e031-2f25-4e21-a3ed-009b5d93411c'); assert.strictEqual(m.text, 'Great'); assert.strictEqual(m.type, 'button');
    assert.strictEqual(F.menuIntent('Check in', 'wa_checkin'), 'checkin'); assert.strictEqual(F.menuIntent('how far', ''), 'hello');
  });
  await test('typed yes and typed cancel', () => {
    for (const t of ['yes', 'Yes!', 'confirm', 'ok', 'go ahead']) assert.ok(F.confirmsTyped(t), t);
    for (const t of ['yes but change the room', 'what is the total', 'no']) assert.ok(!F.confirmsTyped(t), t);
    for (const t of ['cancel', 'Never mind', 'no thanks', 'no']) assert.ok(F.cancelsTyped(t), t);
    assert.ok(!F.cancelsTyped('cancel my booking please'));
    assert.ok(F.looksLikeQuestion('how much is it') && F.looksLikeQuestion('is it free?') && !F.looksLikeQuestion('the studio'));
  });
  const MAP = { 176: { type: 'Studio Room', name: 'Studio Apartment', rate: 30750 }, 183: { type: 'Superior Executive', name: 'Delad Suite', rate: 75000 }, 192: { type: 'Business Executive Room', name: 'Delad Suite', rate: 70000 }, 99: { type: 'studio room', name: 'Studio copy', rate: 1 } };
  await test('a room type is found by the website\'s room id, the lowest id when two map to it', () => {
    assert.strictEqual(F.roomIdFor('Studio Room', MAP), '99', 'ids are compared as numbers: 99 comes before 176');
    assert.strictEqual(F.roomIdFor('Business Executive Room', MAP), '192'); assert.strictEqual(F.roomIdFor('Nothing', MAP), null); assert.strictEqual(F.roomIdFor('Studio Room', null), null);
  });
  await test('the price is rate x rooms x nights, the way the booking is priced', () => {
    assert.deepStrictEqual(F.quote({ 'Studio Room': 30750 }, 'Studio Room', 1, '2026-12-24', '2026-12-25'), { rate: 30750, nights: 1, total: 30750 });
    assert.deepStrictEqual(F.quote({ 'Studio Room': 30750 }, 'Studio Room', 2, '2026-12-24', '2026-12-27'), { rate: 30750, nights: 3, total: 184500 });
    assert.strictEqual(F.quote({ 'Studio Room': null }, 'Studio Room', 1, '2026-12-24', '2026-12-25'), null, 'no price known'); assert.strictEqual(F.quote({ A: 5 }, 'A', 1, '2026-12-25', '2026-12-25'), null);
  });
  await test('the summary says what, when, how much and under whose name', () => {
    const t = F.summaryText({ label: 'Studio Apartment', qty: 1, ci: '2026-12-24', co: '2026-12-25', nights: 1, total: 30750, name: 'Ada Obi' });
    assert.ok(t.startsWith('Studio Apartment\nThu 24 Dec to Fri 25 Dec (1 night)\nTotal: ₦30,750\nName on the booking: Ada Obi'), t);
    assert.ok(/^2 × Studio Apartment\n/.test(F.summaryText({ label: 'Studio Apartment', qty: 2, ci: '2026-12-24', co: '2026-12-26', nights: 2, total: 123000, name: 'A' })));
  });
  await test('WhatsApp buttons: at most three, titles cut to 20 characters', () => {
    const b = F.buttonsMessage('2348012345678', 'Body', [['a', 'Confirm and pay'], ['b', 'x'.repeat(40)], ['c', 'c'], ['d', 'd']]);
    assert.strictEqual(b.interactive.action.buttons.length, 3); assert.strictEqual(b.interactive.action.buttons[1].reply.title.length, 20);
    assert.deepStrictEqual(b.interactive.action.buttons[0], { type: 'reply', reply: { id: 'a', title: 'Confirm and pay' } }); assert.strictEqual(b.type, 'interactive');
  });
  await test('the payment reference starts with the hotel slug, which is the only kind the payment webhook accepts', () => {
    const r = F.orderRef('deerocket'); assert.match(r, /^deerocket-wa-[0-9a-f]{16}$/); assert.notStrictEqual(r, F.orderRef('deerocket'));
    assert.ok(/^[a-z0-9-]+-wa-[0-9a-f]+$/i.test(r), 'and the Flutterwave webhook recognises it as a WhatsApp order');
  });
  await test('the Flutterwave payment request', () => {
    const body = F.paymentRequest({ ref: 'deerocket-wa-abc', amount: 30750, name: 'Ada Obi', waId: '2348012345678', email: 'guest+2348012345678@example.test', redirect: 'https://deerockethotel.com.ng', title: 'Dee Rocket Hotel', description: 'Studio Apartment, Thu 24 Dec to Fri 25 Dec' });
    assert.deepStrictEqual(body, { tx_ref: 'deerocket-wa-abc', amount: 30750, currency: 'NGN', redirect_url: 'https://deerockethotel.com.ng', customer: { email: 'guest+2348012345678@example.test', name: 'Ada Obi', phonenumber: '+2348012345678' },
      customizations: { title: 'Dee Rocket Hotel', description: 'Studio Apartment, Thu 24 Dec to Fri 25 Dec' }, meta: { source: 'alejo-whatsapp' } });
  });
  await test('where the guest can book here, the reply invites them to; otherwise it gives the booking page', () => {
    const said = { reply: 'Free Thu 24 Dec:\n• Studio: ₦30,750' + F.BOOK_HINT, ask_contact: false, kind: 'question', book: true };
    const here = F.forWhatsApp(said, url, true); assert.ok(/book right here/.test(here) && !here.includes(url) && !/button/.test(here), here);
    assert.ok(F.forWhatsApp(said, url, false).includes(url));
    assert.ok(!/book right here/.test(F.forWhatsApp({ reply: 'Check-in is from 2 PM.', ask_contact: false, kind: 'question', book: false }, url, true)));
    assert.ok(!/book right here/.test(F.forWhatsApp({ reply: 'Call 112.', ask_contact: true, kind: 'emergency', book: true }, url, true)));
  });

  console.log(`\n${n} tests passed`);
})().catch((e) => { console.error('FAILED:', e.message); process.exit(1); });
