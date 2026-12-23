// Tests the pure parts of supabase/functions/whatsapp-webhook: reading Meta's call, checking its signature, and wording the reply.
// Run: node execution/test_whatsapp_webhook.js
const fs = require('fs'), path = require('path'), assert = require('assert'), crypto = require('crypto');
const read = (slug) => fs.readFileSync(path.join(__dirname, '..', 'supabase', 'functions', slug, 'index.ts'), 'utf8').replace(/\r\n/g, '\n');   // Windows may store either line ending
const wa = read('whatsapp-webhook'), web = read('web-guest');
const block = (src, a, b) => src.split(a)[1].split(b)[0];
const brain = block(wa, '// ---- pure:start', '// ---- pure:end'), webBrain = block(web, '// ---- pure:start', '// ---- pure:end');
const mine = block(wa, '// ---- wa:start', '// ---- wa:end');
const F = new Function(brain.replace(/^[^\n]*\n/, '') + mine.replace(/^[^\n]*\n/, '') + '; return { signatureOk, hmacHex, sameText, incoming, textOf, forWhatsApp, historyFrom, phoneOf, decide, BOOK_HINT, availabilityText };')();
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
    assert.deepStrictEqual(got, [{ numberId: '1548644234995868', from: '2348012345678', name: 'Ada Obi', id: 'wamid.A', type: 'text', text: 'How much is the studio?' }]);
  });
  await test('a tapped button or list row counts as what the guest said', () => {
    const got = F.incoming(call([
      { from: '2348012345678', id: 'wamid.B', type: 'interactive', interactive: { type: 'button_reply', button_reply: { id: 'x', title: 'Check availability' } } },
      { from: '2348012345678', id: 'wamid.C', type: 'interactive', interactive: { type: 'list_reply', list_reply: { id: 'y', title: 'Studio Room' } } },
      { from: '2348012345678', id: 'wamid.D', type: 'button', button: { text: 'Yes' } }]));
    assert.deepStrictEqual(got.map((x) => x.text), ['Check availability', 'Studio Room', 'Yes']);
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

  console.log(`\n${n} tests passed`);
})().catch((e) => { console.error('FAILED:', e.message); process.exit(1); });
