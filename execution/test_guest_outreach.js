// Tests for the pure part of supabase/functions/guest-outreach/index.ts:  node execution/test_guest_outreach.js
const fs = require('fs'), path = require('path'), assert = require('assert');
const src = fs.readFileSync(path.join(__dirname, '..', 'supabase', 'functions', 'guest-outreach', 'index.ts'), 'utf8');
const pure = src.slice(src.indexOf('// ---- pure:start'), src.indexOf('// ---- pure:end'));
const { compose, e164, message } = new Function(pure + '\nreturn { compose, e164, message };')();
let n = 0;
const test = (name, fn) => { fn(); n++; console.log('ok', name); };

test('Nigerian numbers written the usual ways', () => {
  for (const p of ['08031110000', '0803 111 0000', '0803-111-0000', '+2348031110000', '+234 803 111 0000', '2348031110000', '8031110000', '002348031110000', ' (0803) 111 0000 ']) assert.strictEqual(e164(p), '+2348031110000', p);
});
test('another country only with its plus sign; rubbish is refused', () => {
  assert.strictEqual(e164('+447911123456'), '+447911123456');
  for (const p of ['', null, undefined, 'abc', '123', '0803111', '+0803111000', '12345678901234567', '07911123456789']) assert.strictEqual(e164(p), null, String(p));
});
const row = (o = {}) => ({ id: 7, phone: '0803 111 0000', hotel_name: 'Dee Rocket Hotel', bot: 'DeeRocketBot', guest: 'chidera ozomma', token: 'abc123def456', status: 'booked', at: '2026-12-15T10:00:00Z', tz: 'Africa/Lagos',
  rooms: [{ room_type: 'Standard Room', room_number: null, check_in: '2026-12-16', check_out: '2026-12-18' }], ...o });
test('the first message', () => {
  assert.strictEqual(message(row()), ['Hello Chidera, thank you for choosing Dee Rocket Hotel. Your booking is confirmed.', '', 'Standard Room', 'Check-in: Wed 16 Dec', 'Check-out: Fri 18 Dec (2 nights)', '',
    'Tap this link, then Start, to get your booking updates here and to ask us anything:', 'https://t.me/DeeRocketBot?start=abc123def456', '', 'If you do not want messages from us, reply STOP.'].join('\n'));
});
test('it never shows money, and always the link and the STOP line', () => {
  const m = message(row({ rooms: [{ room_type: 'Studio', room_number: '12', check_in: '2026-12-16', check_out: '2026-12-17' }] }));
  assert.ok(!/₦|paid|balance|total/i.test(m) && m.includes('https://t.me/DeeRocketBot?start=abc123def456') && m.includes('reply STOP') && m.includes('Studio, room 12'));
});
test('checked in at once: a welcome', () => assert.ok(message(row({ status: 'checked_in' })).startsWith('Welcome to Dee Rocket Hotel, Chidera! You are checked in.')));
test('several rooms: one message, counted', () => {
  const rooms = [1, 2, 3].map((i) => ({ room_type: i === 3 ? 'Studio' : 'Standard Room', room_number: null, check_in: '2026-12-16', check_out: '2026-12-17' }));
  const m = message(row({ rooms }));
  assert.ok(m.includes('2 × Standard Room, Studio (3 rooms)') && m.split('Check-in').length === 2);
});
test('rooms with their own dates are listed one by one', () => {
  const m = message(row({ rooms: [{ room_type: 'Studio', check_in: '2026-12-16', check_out: '2026-12-17' }, { room_type: 'Suite', check_in: '2026-12-18', check_out: '2026-12-20' }] }));
  assert.ok(m.includes('• Studio: Wed 16 Dec to Thu 17 Dec') && m.includes('• Suite: Fri 18 Dec to Sun 20 Dec'));
});
test('what a guest typed cannot break the message', () => {
  const m = message(row({ guest: 'x\u0000y\n\nz <b>bad</b>', hotel_name: 'A\nB' }));
  assert.ok(!/\u0000/.test(m) && m.split('\n')[0].startsWith('Hello X,'));
  assert.ok(message(row({ guest: 'x'.repeat(5000) })).length <= 3500);
});
test('nothing to say without rooms, a bot or a link', () => {
  assert.strictEqual(message(row({ rooms: [] })), null);
  assert.strictEqual(message(row({ bot: null })), null);
  assert.strictEqual(message(row({ token: '' })), null);
});
test('compose separates what can be sent from what cannot', () => {
  const r = compose([row(), row({ id: 8, phone: 'none' }), row({ id: 9, rooms: [] }), null]);
  assert.deepStrictEqual(r.send.map((s) => [s.id, s.phone]), [[7, '+2348031110000']]);
  assert.deepStrictEqual(r.bad, [{ id: 8, status: 'bad_number' }, { id: 9, status: 'failed', note: 'nothing to say: no rooms, bot or link' }]);
  assert.deepStrictEqual(compose(null), { send: [], bad: [] });
});
console.log(`\n${n} tests passed`);
