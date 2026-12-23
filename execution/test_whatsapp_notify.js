// Tests the pure part of supabase/functions/whatsapp-notify: which template goes to whom, with what words, and when a line is dropped.
// Run: node execution/test_whatsapp_notify.js
const fs = require('fs'), path = require('path'), assert = require('assert');
const src = fs.readFileSync(path.join(__dirname, '..', 'supabase', 'functions', 'whatsapp-notify', 'index.ts'), 'utf8').replace(/\r\n/g, '\n');
const pure = src.split('// ---- pure:start')[1].split('// ---- pure:end')[0].replace(/^[^\n]*\n/, '');
const F = new Function(pure + '; return { TEMPLATES, plan, render, roomsLine, retryable, clean };')();
const JSONT = JSON.parse(fs.readFileSync(path.join(__dirname, 'whatsapp_templates.json'), 'utf8'));
let n = 0;
const test = (name, fn) => { fn(); n++; console.log('ok', name); };

const stay = (over) => ({ check_in: '2026-12-24', check_out: '2026-12-26', statuses: ['booked'], rooms: [{ room_type: 'Studio', room_number: null, ref: '0F79E031' }], ...over });
const row = (kind, over) => ({ id: 1, kind, hotel_id: 'h', wa_id: '2348031112222', number_id: 'n', booking_id: 'b1b1b1b1-0000-4000-8000-000000000001', guest_name: 'Ada Obi', hotel_name: 'Dee Rocket Hotel',
  checkin_time: '2:00 PM', checkout_time: '12:00 PM', room_map: { 176: { type: 'Studio', name: 'Studio Apartment' } }, stay: stay(), ...over });

test('the templates in the sender are exactly the ones submitted to Meta', () => {
  assert.strictEqual(JSONT.length, Object.keys(F.TEMPLATES).length);
  for (const t of JSONT) {
    const mine = F.TEMPLATES[t.kind];
    assert.ok(mine, t.kind);
    assert.strictEqual(mine.name, t.name); assert.strictEqual(mine.language, t.language); assert.strictEqual(mine.body, t.body);
    assert.deepStrictEqual(mine.buttons, t.buttons, t.name);
    const vars = [...new Set([...t.body.matchAll(/\{\{(\d+)\}\}/g)].map((m) => Number(m[1])))].sort();
    assert.deepStrictEqual(vars, vars.map((_v, i) => i + 1), 'variables are numbered 1..n: ' + t.name);
    assert.strictEqual(t.examples.length, vars.length, 'one example per variable: ' + t.name);
    assert.ok(t.category === 'UTILITY' && t.buttons.every((b) => b.text.length <= 25) && t.buttons.length <= 3);
    assert.ok(!/^\{\{|\}\}$/.test(t.body.trim()), 'Meta rejects a body that starts or ends with a variable: ' + t.name);
  }
});
test('confirmation: rooms, dates and reference in the words the guest knows', () => {
  const p = F.plan(row('confirmed'));
  assert.strictEqual(p.template.name, 'booking_confirmed');
  assert.deepStrictEqual(p.template.components[0].parameters.map((x) => x.text), ['Ada', 'Dee Rocket Hotel', 'Studio Apartment', 'Thu 24 Dec to Sat 26 Dec (2 nights)', '0F79E031']);
  assert.ok(p.text.startsWith('Hello Ada, your booking at Dee Rocket Hotel is confirmed.') && p.text.includes('Reference: 0F79E031'), p.text);
  assert.deepStrictEqual(p.template.components[1], { type: 'button', sub_type: 'quick_reply', index: '0', parameters: [{ type: 'payload', payload: 'wa_mybooking' }] });
  const two = F.plan(row('confirmed', { stay: stay({ rooms: [{ room_type: 'Studio', room_number: '12', ref: 'AAAA1111' }, { room_type: 'Studio', room_number: '14', ref: 'BBBB2222' }] }) }));
  assert.strictEqual(two.template.components[0].parameters[2].text, '2 × Studio Apartment (rooms 12, 14)');
  assert.strictEqual(two.template.components[0].parameters[4].text, 'AAAA1111, BBBB2222');
});
test('reminder, checkout and thank-you', () => {
  const r = F.plan(row('reminder'));
  assert.deepStrictEqual(r.template.components[0].parameters.map((x) => x.text), ['Ada', 'Dee Rocket Hotel', 'Thu 24 Dec', '2:00 PM']);
  assert.ok(r.text.includes('starts tomorrow, Thu 24 Dec.') && r.text.includes('Check-in is from 2:00 PM.'));
  assert.strictEqual(F.plan(row('reminder', { checkin_time: null })).template.components[0].parameters[3].text, 'the afternoon');
  const c = F.plan(row('checkout', { stay: stay({ statuses: ['checked_in'] }) }));
  assert.deepStrictEqual(c.template.components[0].parameters.map((x) => x.text), ['Ada', 'Dee Rocket Hotel', '12:00 PM']);
  assert.strictEqual(F.plan(row('checkout', { checkout_time: '', stay: stay({ statuses: ['checked_in'] }) })).template.components[0].parameters[2].text, 'midday');
  const t = F.plan(row('thanks', { stay: stay({ statuses: ['checked_out'] }) }));
  assert.deepStrictEqual(t.template.components.filter((x) => x.type === 'button').map((x) => x.parameters[0].payload),
    ['wa_rate_5:b1b1b1b1-0000-4000-8000-000000000001', 'wa_rate_3:b1b1b1b1-0000-4000-8000-000000000001', 'wa_rate_1:b1b1b1b1-0000-4000-8000-000000000001']);
  assert.ok(t.buttons.join() === 'Great,Okay,Not good');
});
test('welcome for a walk-in: room, stay and check-out in one clean message', () => {
  const w = F.plan(row('welcome', { stay: stay({ statuses: ['checked_in'], check_in: '2026-12-23', check_out: '2026-12-25', rooms: [{ room_type: 'Studio', room_number: '12', ref: 'AAAA1111' }] }) }));
  assert.strictEqual(w.template.name, 'walkin_welcome');
  assert.deepStrictEqual(w.template.components[0].parameters.map((x) => x.text),
    ['Ada', 'Dee Rocket Hotel', 'Studio Apartment (room 12), Wed 23 Dec to Fri 25 Dec (2 nights)', 'Fri 25 Dec by 12:00 PM']);
  assert.ok(w.text.startsWith('Hello Ada, welcome to Dee Rocket Hotel.') && w.text.includes('Your stay: Studio Apartment (room 12)') && w.text.includes('Check-out: Fri 25 Dec by 12:00 PM'), w.text);
  assert.deepStrictEqual(w.template.components.filter((x) => x.type === 'button').map((x) => x.parameters[0].payload), ['wa_mybooking', 'wa_checkout']);
  assert.deepStrictEqual(w.buttons, ['My booking', 'Check out']);
  const noRoom = F.plan(row('welcome', { checkout_time: null, stay: stay({ statuses: ['booked'], rooms: [{ room_type: 'Deluxe', room_number: null, ref: 'X' }] }) }));
  assert.ok(noRoom.template.components[0].parameters[2].text.startsWith('Deluxe, ') && noRoom.template.components[0].parameters[3].text.endsWith('by midday'), JSON.stringify(noRoom.template.components[0].parameters));
  assert.ok(F.plan(row('welcome', { stay: stay({ statuses: ['checked_out'] }) })).skip && F.plan(row('welcome', { stay: stay({ statuses: ['cancelled'] }) })).skip, 'gone: dropped');
});
test('a line is dropped when the stay has moved on', () => {
  assert.ok(F.plan(row('confirmed', { stay: stay({ statuses: ['checked_in'] }) })).skip);
  assert.ok(F.plan(row('reminder', { stay: stay({ statuses: ['booked', 'checked_in'] }) })).skip);
  assert.ok(F.plan(row('checkout', { stay: stay({ statuses: ['checked_out'] }) })).skip);
  assert.ok(F.plan(row('thanks', { stay: stay({ statuses: ['booked'] }) })).skip);
  assert.ok(F.plan(row('confirmed', { stay: null })).skip);
  assert.ok(F.plan(row('confirmed', { stay: stay({ statuses: [] }) })).skip);
  assert.ok(F.plan(row('nonsense')).skip);
});
test('what goes into a template variable is one clean line, never empty', () => {
  const p = F.plan(row('confirmed', { guest_name: '  \n\tAda\n Obi ', hotel_name: 'Dee\nRocket\t\tHotel', guest_name2: 1 }));
  for (const x of p.template.components[0].parameters) assert.ok(x.text.length > 0 && !/[\n\t]|\s{4}/.test(x.text), JSON.stringify(x));
  assert.strictEqual(p.template.components[0].parameters[0].text, 'Ada');
  const blank = F.plan(row('thanks', { guest_name: '', hotel_name: '', stay: stay({ statuses: ['checked_out'] }) }));
  assert.deepStrictEqual(blank.template.components[0].parameters.map((x) => x.text), ['there', 'our hotel']);
  assert.ok(F.plan(row('confirmed', { hotel_name: 'x'.repeat(500) })).template.components[0].parameters[1].text.length <= 60);
});
test('which send failures are worth another try', () => {
  assert.ok(F.retryable(500, 0) && F.retryable(0, 0) && F.retryable(429, 130429) && F.retryable(400, 131056));
  assert.ok(!F.retryable(400, 131026), 'not on WhatsApp');
  assert.ok(!F.retryable(400, 132001), 'template missing');
  assert.ok(!F.retryable(401, 190), 'bad token');
});
console.log(n + ' tests passed');
