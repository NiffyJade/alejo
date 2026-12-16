// Tests for the pure part of supabase/functions/staff-alerts/index.ts:  node execution/test_staff_alerts.js
const fs = require('fs');
const path = require('path');
const src = fs.readFileSync(path.join(__dirname, '..', 'supabase', 'functions', 'staff-alerts', 'index.ts'), 'utf8');
const pure = src.slice(src.indexOf('// ---- pure:start'), src.indexOf('// ---- pure:end'));
const { compose, naira, day } = new Function(pure + '\nreturn { compose, naira, day };')();

let pass = 0, fail = 0;
const eq = (name, got, want) => {
  if (JSON.stringify(got) === JSON.stringify(want)) pass += 1;
  else { fail += 1; console.log('FAIL ' + name + '\n  got:  ' + JSON.stringify(got) + '\n  want: ' + JSON.stringify(want)); }
};

let n = 0;
const row = (kind, booking, o = {}) => ({ id: ++n, hotel_id: 'h1', kind, booking_id: o.booking_id || 'b' + n, by: o.by === undefined ? null : o.by, tz: 'Africa/Lagos',
  booking: booking === null ? null : { group_id: null, guest: 'Chi Obi', phone: '08030000000', room_type: 'Standard Room', room_number: null, check_in: '2026-12-15', check_out: '2026-12-17',
    status: 'booked', source: 'walk-in', by_login: !!o.by, total: 83500, paid: 83500, method: 'Transfer', ...booking } });

eq('money and dates', [naira(1108480), naira('x'), naira(30750.4), day('2026-12-15'), day('nope')], ['₦1,108,480', '₦0', '₦30,750', 'Tue 15 Dec', '']);

// a walk-in entered at the desk, paid in full
eq('walk-in, paid in full', compose([row('booked', {}, { by: 'Tolani' })]).messages[0].text,
  ['🆕 New booking · Walk-in', 'Chi Obi · 08030000000', 'Standard Room', 'Tue 15 Dec to Thu 17 Dec (2 nights)', 'Total ₦83,500 · Paid ₦83,500 (Transfer) · Paid in full', 'Entered by Tolani'].join('\n'));

// part paid, checked in at once, with a room number
eq('part paid and checked in at once', compose([row('booked', { status: 'checked_in', room_number: '204', paid: 20000, method: 'Cash' }, { by: 'Tolani' })]).messages[0].text,
  ['🆕 New booking · Walk-in · checked in now', 'Chi Obi · 08030000000', 'Standard Room, room 204', 'Tue 15 Dec to Thu 17 Dec (2 nights)', 'Total ₦83,500 · Paid ₦20,000 (Cash) · Balance ₦63,500', 'Entered by Tolani'].join('\n'));

// nothing paid
eq('nothing paid', compose([row('booked', { paid: 0, method: null }, { by: 'Adeola' })]).messages[0].text.split('\n')[4], 'Total ₦83,500 · Paid ₦0 · Balance ₦83,500');

// no login: the website and the phone assistant
eq('website booking', compose([row('booked', { source: 'online' })]).messages[0].text.split('\n').filter((l) => /Website|Booked on/.test(l)),
  ['🆕 New booking · Website', 'Booked on the website']);
eq('phone assistant', compose([row('booked', { source: 'phone' })]).messages[0].text.endsWith('Booked by the phone assistant'), true);
eq('a staff login that is not on the team list says nothing about who',
  compose([row('booked', { by_login: true }, { by: null })]).messages[0].text.includes('Entered'), false);
eq('no source recorded', compose([row('booked', { source: null }, { by: 'T' })]).messages[0].text.startsWith('🆕 New booking · Source not recorded'), true);

// three rooms in one booking are ONE message
const grp = ['g1'];
const three = compose([row('booked', { group_id: 'g1', total: 83500, paid: 50000 }, { by: 'Tolani', booking_id: 'r1' }),
  row('booked', { group_id: 'g1', total: 83500, paid: 50000 }, { by: 'Tolani', booking_id: 'r2' }),
  row('booked', { group_id: 'g1', room_type: 'Studio', total: 30750, paid: 0 }, { by: 'Tolani', booking_id: 'r3' })]);
eq('one message for a group', three.messages.length, 1);
eq('its ids are all three', three.messages[0].ids.length, 3);
eq('group text', three.messages[0].text,
  ['🆕 New booking · Walk-in', 'Chi Obi · 08030000000', '2 × Standard Room, Studio (3 rooms)', 'Tue 15 Dec to Thu 17 Dec (2 nights)', 'Total ₦197,750 · Paid ₦100,000 (Transfer) · Balance ₦97,750', 'Entered by Tolani'].join('\n'));

// rooms of a group with their own dates are listed one by one
eq('own dates are listed', compose([row('booked', { group_id: 'g2' }, { by: 'T', booking_id: 'a' }), row('booked', { group_id: 'g2', check_out: '2026-12-16' }, { by: 'T', booking_id: 'b' })]).messages[0].text.includes('• Standard Room: Tue 15 Dec to Wed 16 Dec (1 night)'), true);

// two separate bookings are two messages, in the order they happened
const two = compose([row('booked', { guest: 'A' }, { by: 'T' }), row('booked', { guest: 'B' }, { by: 'T' })]);
eq('two bookings, two messages', [two.messages.length, two.messages[0].text.includes('\nA'), two.messages[1].text.includes('\nB')], [2, true, true]);

// check-in and check-out
eq('check-in with a balance', compose([row('checked_in', { room_number: '204', paid: 20000 }, { by: 'Tolani' })]).messages[0].text,
  ['✅ Checked in', 'Chi Obi · Standard Room, room 204', 'Until Thu 17 Dec (2 nights)', 'Still to pay: ₦63,500', 'Checked in by Tolani'].join('\n'));
eq('check-in by the guest on Telegram', compose([row('checked_in', {})]).messages[0].text.split('\n').pop(), 'The guest tapped Check in on Telegram');
eq('check-out, nothing owed', compose([row('checked_out', { room_number: '204' }, { by: 'Tolani' })]).messages[0].text,
  ['🚪 Checked out', 'Chi Obi · Standard Room, room 204', 'Tue 15 Dec to Thu 17 Dec (2 nights)', 'Checked out by Tolani'].join('\n'));
eq('check-out with money owing', compose([row('checked_out', { paid: 40000 }, { by: 'Tolani' })]).messages[0].text.includes('⚠️ ₦43,500 was not paid'), true);
eq('check-out by the guest', compose([row('checked_out', {})]).messages[0].text.endsWith('The guest tapped Check out on Telegram'), true);

// a stay written down after it began says so; one entered as already left says that too
const late = compose([{ ...row('booked', { check_in: '2026-12-14', check_out: '2026-12-16', status: 'checked_in' }, { by: 'Tolani' }), at: '2026-12-15T10:30:00Z', tz: 'Africa/Lagos' }]).messages[0].text.split('\n');
eq('late: header, then the note after the dates', [late[0], late[4]], ['🆕 New booking · Walk-in · checked in now', '⏪ Recorded late: the stay began Mon 14 Dec']);
eq('not late when entered on the arrival day', compose([{ ...row('booked', { check_in: '2026-12-15' }, { by: 'T' }), at: '2026-12-15T10:30:00Z', tz: 'Africa/Lagos' }]).messages[0].text.includes('Recorded late'), false);
eq('the hotel clock decides the day (23:30 UTC is already tomorrow in Lagos)', compose([{ ...row('booked', { check_in: '2026-12-15' }, { by: 'T' }), at: '2026-12-15T23:30:00Z', tz: 'Africa/Lagos' }]).messages[0].text.includes('Recorded late'), true);
eq('no time given: never says late', compose([row('booked', { check_in: '2020-01-01' }, { by: 'T' })]).messages[0].text.includes('Recorded late'), false);
eq('already left', compose([{ ...row('booked', { check_in: '2026-12-13', check_out: '2026-12-14', status: 'checked_out' }, { by: 'T' }), at: '2026-12-15T10:30:00Z', tz: 'Africa/Lagos' }]).messages[0].text.split('\n')[0], '🆕 New booking · Walk-in · already checked out');

// closed automatically: ONE summary for a hotel, never one per stay; another hotel has its own
const autos = [];
for (let i = 1; i <= 17; i += 1) autos.push(row('auto_closed', { guest: 'Guest ' + i, room_number: String(100 + i), paid: i === 2 ? 0 : 83500 }));
autos.push({ ...row('auto_closed', {}), hotel_id: 'h2' });
const auto = compose(autos);
eq('one summary per hotel', auto.messages.map((m) => [m.hotel_id, m.ids.length]), [['h1', 17], ['h2', 1]]);
eq('summary header and cap', [auto.messages[0].text.split('\n')[0], auto.messages[0].text.split('\n').filter((l) => l.startsWith('•')).length, auto.messages[0].text.endsWith('and 2 more')],
  ['🕛 17 stays were closed automatically', 15, true]);
eq('summary shows what was owed', auto.messages[0].text.includes('• Guest 2, Standard Room, room 102, left Thu 17 Dec, ₦83,500 not paid'), true);
eq('one stay', compose([row('auto_closed', {})]).messages[0].text.split('\n')[0], '🕛 1 stay was closed automatically');

// a booking deleted before its message went out is dropped, not sent
const missing = row('booked', null);
const gone = compose([missing, row('booked', {}, { by: 'T' })]);
eq('deleted booking is dropped, the other is sent', [gone.dropped, gone.messages.length], [[missing.id], 1]);

// what a guest typed is plain text and cannot break the message
const rude = compose([row('booked', { guest: 'Bob\n🆕 Fake\u0000alert ' + 'x'.repeat(200), phone: '0803\n999' }, { by: 'T' })]).messages[0].text;
eq('a name cannot add lines (header, guest, room, dates, total, who)', rude.split('\n').length, 6);
eq('name and phone are cut and flattened', [rude.split('\n')[1].length <= 60 + 3 + 25, /[\u0000-\u0009]/.test(rude)], [true, false]);
eq('every message fits in Telegram', compose(autos).messages.every((m) => m.text.length <= 3500), true);
eq('nothing in, nothing out', compose([]), { messages: [], dropped: [] });
eq('rubbish in', compose(null), { messages: [], dropped: [] });

// ---- the guest's own confirmation (sql/060): goes to the guest's chat, with no money and nothing internal
const grow = (booking, o = {}) => ({ ...row('guest_booked', { guest: 'chidera ozomma', guest_chat: 555111, ...booking }), hotel_name: 'Dee Rocket Hotel', at: o.at || '2026-12-14T10:00:00Z' });
{
  const m = compose([grow({ check_in: '2026-12-16', check_out: '2026-12-18' })]).messages[0];
  eq('guest message goes to the guest\'s own chat', [m.to, m.hotel_id], [555111, 'h1']);
  eq('guest message, arriving later', m.text,
    ['Hello Chidera, your booking at Dee Rocket Hotel is confirmed. ✅', '', 'Standard Room', 'Check-in: Wed 16 Dec', 'Check-out: Fri 18 Dec (2 nights)', '',
     'I will send you a reminder the day before you arrive. If you need anything before then, just message me here.'].join('\n'));
  eq('guest message never shows money or the staff', /₦|Paid|Balance|Entered|Total/.test(m.text), false);
}
eq('arriving today: no "day before" promise', compose([grow({ check_in: '2026-12-15', check_out: '2026-12-17' }, { at: '2026-12-15T09:00:00Z' })]).messages[0].text.split('\n').pop(),
  'We look forward to seeing you. If you need anything, just message me here.');
eq('checked in at once: a welcome with the check-out day', compose([grow({ status: 'checked_in' }, { at: '2026-12-15T09:00:00Z' })]).messages[0].text,
  ['Welcome to Dee Rocket Hotel, Chidera! You are checked in. ✅', '', 'Standard Room', 'Check-out: Thu 17 Dec (2 nights)', '', 'If you need anything during your stay, just message me here.'].join('\n'));
{
  const rooms = [1, 2, 3].map((i) => grow({ group_id: 'g9', room_type: i === 3 ? 'Studio' : 'Standard Room' }));
  const r = compose(rooms);
  eq('three rooms of one booking: ONE message to the guest', [r.messages.length, r.messages[0].text.includes('2 × Standard Room, Studio (3 rooms)')], [1, true]);
}
eq('two guests of one hotel get two separate messages', compose([grow({ guest_chat: 1, group_id: 'a' }), grow({ guest_chat: 2, group_id: 'b' })]).messages.map((m) => m.to), [1, 2]);
eq('a guest no longer on Telegram is dropped, not sent', (() => { const r = compose([grow({ guest_chat: null })]); return [r.messages.length, r.dropped.length]; })(), [0, 1]);
eq('staff and guest messages for one booking stay separate', (() => { const r = compose([row('booked', {}, { booking_id: 'same', by: 'T' }), { ...grow({}), booking_id: 'same' }]); return r.messages.map((m) => !!m.to); })(), [false, true]);
eq('a long guest message still fits', compose([grow({ guest: 'x'.repeat(500) })]).messages[0].text.length <= 3500, true);

console.log(`\n${pass}/${pass + fail} passed`);
process.exit(fail ? 1 : 0);
