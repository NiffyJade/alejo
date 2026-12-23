// Tests the pure part of supabase/functions/wa-pay: what the WhatsApp payment page is told about an order, and what it is never told.
// Run: node execution/test_wa_pay.js
const fs = require('fs'), path = require('path'), assert = require('assert');
const src = fs.readFileSync(path.join(__dirname, '..', 'supabase', 'functions', 'wa-pay', 'index.ts'), 'utf8').replace(/\r\n/g, '\n');
const pure = src.split('// ---- pure:start')[1].split('// ---- pure:end')[0].replace(/^[^\n]*\n/, '');
const F = new Function(pure + '; return { clean, refOk, dayLabel, nightsBetween, goodKey, shape };')();
let n = 0;
const test = (name, fn) => { fn(); n++; console.log('ok', name); };

const SECRET = 'FLWSECK' + '_TEST-' + 'a'.repeat(32) + '-X';   // made up: the shape of a secret key, never a real one
const KEY = 'FLWPUBK_TEST-ad5ec0e8235f437d54c3ff50c227ceae-X';
const NOW = Date.parse('2026-12-23T10:00:00Z');
const order = (over) => ({ status: 'awaiting', check_in: '2026-12-24', check_out: '2026-12-26', rooms: [{ id: '176', qty: 2 }], amount: 61500, name: 'Ada Obi', wa_id: '2348031112222',
  expires_at: '2026-12-23T10:20:00Z', link: 'secret-link', email: 'guest+x@y', ...over });
const base = (over) => ({ order: order(), roomMap: { 176: { type: 'Studio', name: 'Studio Apartment' } }, hotelName: 'Dee Rocket Hotel', publicKey: KEY, displayPhone: '+234 811 361 9396', now: NOW, ...over });

test('references: only the long random ones the chat makes are looked up', () => {
  assert.ok(F.refOk('deerocket-wa-0123456789abcdef'));
  assert.ok(F.refOk('deerocket-wa-0123456789'));
  for (const bad of ['', 'deerocket-wa-', 'deerocket-wa-xyz', 'deerocket-wa-abc', 'deerocket-0123456789abcdef', "x'; drop-wa-0123456789", 'DEEROCKET-wa-0123456789', null, undefined])
    assert.ok(!F.refOk(bad), String(bad));
});
test('only Flutterwave public keys are passed to the page', () => {
  assert.ok(F.goodKey(KEY)); assert.ok(F.goodKey('FLWPUBK-037ca596239e6cc71b4b7721570ce221-X'));
  for (const bad of ['', null, SECRET, 'FLWSECK-abcdefghijklmnop', 'FLWPUBK-', 'x FLWPUBK-abcdefghijkl']) assert.ok(!F.goodKey(bad), String(bad));
});
test('an order waiting for payment gives the page what it shows and what the popup needs', () => {
  const r = F.shape(base());
  assert.strictEqual(r.ok, true); assert.strictEqual(r.status, 'awaiting');
  assert.strictEqual(r.hotel, 'Dee Rocket Hotel'); assert.strictEqual(r.what, '2 × Studio Apartment');
  assert.strictEqual(r.when, 'Thu 24 Dec to Sat 26 Dec (2 nights)');
  assert.strictEqual(r.amount, 61500); assert.strictEqual(r.currency, 'NGN'); assert.strictEqual(r.name, 'Ada Obi');
  assert.strictEqual(r.phone, '+2348031112222'); assert.strictEqual(r.wa_link, 'https://wa.me/2348113619396'); assert.strictEqual(r.public_key, KEY);
});
test('the page is never told the payment link, the email or the key unless it must pay', () => {
  const r = F.shape(base());
  assert.ok(!('link' in r) && !('email' in r));
  for (const status of ['booked', 'failed']) { const x = F.shape(base({ order: order({ status }) })); assert.strictEqual(x.status, status); assert.ok(!('public_key' in x), status); }
});
test('a link past its time says expired, and gets no key', () => {
  const r = F.shape(base({ now: Date.parse('2026-12-23T10:21:00Z') }));
  assert.strictEqual(r.status, 'expired'); assert.ok(!('public_key' in r)); assert.strictEqual(r.ok, true);
});
test('a paid order stays booked even after its time has passed', () => {
  const r = F.shape(base({ order: order({ status: 'booked' }), now: Date.parse('2026-12-24T10:00:00Z') }));
  assert.strictEqual(r.status, 'booked');
});
test('a hotel with no usable public key cannot be paid here', () => {
  for (const publicKey of [null, '', SECRET]) assert.deepStrictEqual(F.shape(base({ publicKey })), { ok: false, reason: 'not_set_up' });
});
test('an unknown order is just unknown', () => assert.deepStrictEqual(F.shape(base({ order: null })), { ok: false, reason: 'unknown' }));
test('one night reads as one night, and a missing room name falls back', () => {
  const r = F.shape(base({ order: order({ check_out: '2026-12-25', rooms: [{ id: '999', qty: 1 }] }) }));
  assert.ok(r.when.endsWith('(1 night)')); assert.strictEqual(r.what, 'Room');
});
test('text from the database is cleaned before the page shows it', () => {
  const r = F.shape(base({ order: order({ name: '  Ada\n\tObi  ' }), hotelName: 'Dee\u0000 Rocket' }));
  assert.strictEqual(r.name, 'Ada Obi'); assert.strictEqual(r.hotel, 'Dee  Rocket'.replace(/\s+/g, ' '));
});
console.log(`\n${n} tests passed`);
