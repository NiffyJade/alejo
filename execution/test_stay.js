// Offline test of the Bookings stay-panel rules (website/app/stay-core.js). Usage:  node execution/test_stay.js
const path = require('path');
const S = require(path.join(__dirname, '..', 'website', 'app', 'stay-core.js'));
let fails = 0, n = 0;
const eq = (name, got, want) => { n++; const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) fails++; console.log((ok ? 'PASS ' : 'FAIL ') + name + (ok ? '' : '\n   got  ' + JSON.stringify(got) + '\n   want ' + JSON.stringify(want))); };

const T = '2026-11-24';
const stay = (o) => Object.assign({ ref: 'AL-1', stage: 0, in: T, out: '2026-11-26', total: 100000, paid: 0 }, o);

// the main button
eq('a stay arriving today is checked in with "Check in guest"', S.primary(stay({ stage: 0 }), T), { act: 'checkin', label: 'Check in guest', early: false });
eq('a reminded stay arriving today is also checked in', S.primary(stay({ stage: 1 }), T).act, 'checkin');
eq('a stay arriving tomorrow says "Check in early" and asks for confirmation', S.primary(stay({ in: '2026-11-25' }), T), { act: 'checkin', label: 'Check in early', early: true });
eq('a stay that should have arrived yesterday can still be checked in', S.primary(stay({ in: '2026-11-23' }), T).early, false);
eq('a guest in the house is checked out', S.primary(stay({ stage: 2 }), T), { act: 'checkout', label: 'Check out guest', early: false });
eq('a guest who was sent the checkout reminder is checked out', S.primary(stay({ stage: 3 }), T).act, 'checkout');
eq('a checked-out stay has no main button', S.primary(stay({ stage: 4 }), T), null);
eq('a thanked stay has no main button', S.primary(stay({ stage: 5 }), T), null);

// money
eq('nothing paid: unpaid, the whole total is the balance', S.pay(stay({ paid: 0 })), { state: 'unpaid', paid: 0, total: 100000, balance: 100000, pct: 0 });
eq('part paid shows the share', S.pay(stay({ paid: 25000 })), { state: 'part', paid: 25000, total: 100000, balance: 75000, pct: 25 });
eq('fully paid has no balance', S.pay(stay({ paid: 100000 })), { state: 'paid', paid: 100000, total: 100000, balance: 0, pct: 100 });
eq('an overpayment never shows a negative balance or more than 100%', [S.pay(stay({ paid: 120000 })).balance, S.pay(stay({ paid: 120000 })).pct], [0, 100]);
eq('a stay with no rate has no payment state (no divide by zero)', S.pay(stay({ total: 0 })).state, 'none');

// how it was paid, and what the website said (sql/044)
const paid = (amount, method) => ({ amount, method });
eq('methods are shown in words', ['transfer', 'pos', 'flutterwave', 'cash', ''].map(S.methodName), ['Bank transfer', 'POS / card', 'Flutterwave', 'Cash', '']);
eq('paid by lists each method once, ignoring refunds and blanks', S.paidWith(stay({ payments: [paid(5000, 'cash'), paid(5000, 'cash'), paid(1000, 'transfer'), paid(-500, 'pos'), paid(100, '')] })), 'Cash and Bank transfer');
eq('nothing recorded: no method', S.paidWith(stay({})), '');
eq('a desk booking has no website payment', S.website(stay({ webPay: '' })), null);
const flw = S.website(stay({ id: 'a', webPay: 'flutterwave', webRef: 'x-123' }));
eq('a Flutterwave booking with no money recorded is unconfirmed and says what to search', [flw.name, flw.method, flw.confirmed, /Search Flutterwave for x-123/.test(flw.text)], ['Flutterwave', 'flutterwave', false, true]);
const bank = S.website(stay({ id: 'a', webPay: 'bank_transfer', webRef: 'B-1', webProof: 'https://x.test/p.png' }));
eq('a bank transfer points to the bank and the receipt', [bank.method, bank.proof, /bank account and their receipt/.test(bank.text)], ['transfer', 'https://x.test/p.png', true]);
eq('a receipt that is not a secure link is dropped', S.website(stay({ webPay: 'bank_transfer', webProof: 'javascript:alert(1)' })).proof, '');
eq('once money is recorded it is confirmed and the warning goes', [S.website(stay({ id: 'a', webPay: 'flutterwave', paid: 30000 })).confirmed, S.website(stay({ id: 'a', webPay: 'flutterwave', paid: 30000 })).text], [true, '']);
const two = [stay({ id: 'a', webPay: 'flutterwave', webRef: 'x', paid: 60000 }), stay({ id: 'b', webPay: 'flutterwave', webRef: 'x' }), stay({ id: 'c', webPay: 'flutterwave', webRef: 'y' })];
eq('money on one room of a website booking covers its other rooms, and says so', [S.website(two[1], two).confirmed, /another of its rooms/.test(S.website(two[1], two).text)], [true, true]);
eq('but not another website booking', S.website(two[2], two).confirmed, false);

// nights, agreed prices and several rooms (sql/045)
eq('19 nights from a check-in gives the check-out date', S.addDays('2026-12-09', 19), '2026-12-28');
eq('across a month and a year end', [S.addDays('2026-12-31', 1), S.nightsBetween('2026-12-20', '2027-01-08')], ['2027-01-01', 19]);
eq('an agreed price is kept and the percentage worked out', S.discounted(30750, 'price', '25325'), { ok: true, rate: 25325, percent: 17.64, price: 25325 });
eq('any amount is accepted, kobo too', [S.discounted(100000, 'price', '350').rate, S.discounted(120000, 'price', '99999.5').rate], [350, 99999.5]);
eq('a percentage rounds to the whole naira', S.discounted(41750, 'percent', '15'), { ok: true, rate: 35488, percent: 15, price: null });
eq('no figure means the normal price', S.discounted(30750, 'price', ''), { ok: true, rate: 30750, percent: 0, price: null });
eq('a price above the normal one, or below zero, is not usable', [S.discounted(30750, 'price', 31000).ok, S.discounted(30750, 'price', -1).ok, S.discounted(30750, 'percent', 101).ok], [false, false, false]);
const TY = [{ name: 'Studio', rate: 30750 }, { name: 'Apartment', rate: 120000 }];
const q = S.quote([{ type: 'Studio', qty: 2, mode: 'price', value: '25325' }, { type: 'Apartment', qty: '1', mode: 'percent', value: '' }], TY, 19);
eq('several room types add up', [q.rooms, q.total, q.ok, q.rows[0].total], [3, 19 * (25325 * 2 + 120000), true, 962350]);
const qb = S.quote([{ type: 'Studio', qty: 3, mode: 'price', value: '25000', bump: 2, bumpRate: 25000.01 }], TY, 1);
eq('rooms that pay one kobo more still add up to an agreed total', [qb.rows[0].bump, qb.rows[0].total, qb.total], [2, 75000.02, 75000.02]);
const q3 = S.quote([{ type: 'Apartment', qty: 1, mode: 'price', value: '33333.3333' }], TY, 3);
eq('an agreed total over 3 nights is exact (100,000 a stay)', [q3.rows[0].rate, q3.rows[0].total, q3.ok], [33333.3333, 100000, true]);
const q7 = S.quote([{ type: 'Apartment', qty: 2, mode: 'price', value: String(350000.01 / 7), bump: 1, bumpRate: 350000.02 / 7 }], TY, 7);
eq('an uneven total over 7 nights and 2 rooms is exact to the kobo', [q7.rows[0].total], [700000.03]);
eq('a bump is never more than the rooms in the line', S.quote([{ type: 'Studio', qty: 2, mode: 'price', value: '25000', bump: 5 }], TY, 1).rows[0].bump, 2);
eq('a line with no rooms is not ready', S.quote([{ type: 'Studio', qty: 0, mode: 'percent', value: '' }], TY, 2).ok, false);
const qn = S.quote([{ type: 'Studio', qty: 2, mode: 'percent', value: '' }, { type: 'Apartment', qty: 1, mode: 'percent', value: '', nights: '5' }, { type: 'Studio', qty: 1, mode: 'percent', value: '', nights: '' }], TY, 3);
eq('rooms can stay different nights; a blank follows the booking', [qn.rows.map((r) => r.nights), qn.total, qn.mixed, qn.ok], [[3, 5, 3], 3 * 30750 * 3 + 5 * 120000, true, true]);
const qa = S.quote([{ type: 'Studio', qty: 2, mode: 'percent', value: '' }, { type: 'Studio', qty: 1, mode: 'percent', value: '', checkIn: '2026-12-12' }, { type: 'Apartment', qty: 1, mode: 'percent', value: '', nights: '4', checkIn: '2026-12-11' }], TY, 2, '2026-12-10');
eq('rooms can arrive on other days: a blank stays as long as the booking, nights count from the room own arrival',
  [qa.rows.map((r) => [r.ci, r.co]), qa.total, qa.mixed, qa.ok], [[['2026-12-10', '2026-12-12'], ['2026-12-12', '2026-12-14'], ['2026-12-11', '2026-12-15']], 2 * 2 * 30750 + 2 * 30750 + 4 * 120000, true, true]);
eq('an arrival that is not a real day is not usable', ['soon', '2026-02-31', '10/12/2026'].map((d) => S.quote([{ type: 'Studio', qty: 1, mode: 'percent', value: '', checkIn: d }], TY, 2, '2026-12-10').ok), [false, false, false]);
eq('rooms of one type that overlap are all needed at once; others are not', S.needs(qa.rows), [2, 1, 1]);
eq('two stays in a row need one room at a time', S.needs(S.quote([{ type: 'Studio', qty: 1, mode: 'percent', value: '' }, { type: 'Studio', qty: 1, mode: 'percent', value: '', checkIn: '2026-12-12' }], TY, 2, '2026-12-10').rows), [1, 1]);
eq('overlapping stays of the same type add up', S.needs(S.quote([{ type: 'Studio', qty: 2, mode: 'percent', value: '' }, { type: 'Studio', qty: 1, mode: 'percent', value: '', checkIn: '2026-12-11' }], TY, 2, '2026-12-10').rows), [3, 3]);
const sl = (id, type, rate, total, o) => Object.assign({ id, ref: id.toUpperCase(), type, roomNo: '', in: '2026-12-09', out: '2026-12-12', nights: 3, listRate: rate, total, discount: 0 }, o || {});
const SR = [sl('a1', '1 Bed Apartment', 120000, 360000), sl('d1', 'Delad Room', 51750, 155250), sl('d2', 'Delad Room', 51750, 155250), sl('a2', '1 Bed Apartment', 120000, 360000)];
const SL = S.slipLines(SR);
eq('the slip joins identical rooms into one line with all their references', SL.map((g) => [g.qty, g.type, g.gross, g.total, g.refs]), [[2, '1 Bed Apartment', 720000, 720000, ['A1', 'A2']], [2, 'Delad Room', 310500, 310500, ['D1', 'D2']]]);
eq('rooms with another number of nights, a room number or a price stay on their own line', S.slipLines([sl('a', 'Studio', 30000, 90000), sl('b', 'Studio', 30000, 150000, { out: '2026-12-14', nights: 5 }), sl('c', 'Studio', 30000, 90000, { roomNo: '204' }), sl('d', 'Studio', 30000, 81000, { discount: 10 })]).map((g) => g.qty), [1, 1, 1, 1]);
eq('a discount is kept on the line', S.slipLines([sl('a', 'Studio', 30000, 81000, { discount: 10 }), sl('b', 'Studio', 30000, 81000, { discount: 10 })]).map((g) => [g.qty, g.gross, g.total, g.discount]), [[2, 180000, 162000, 10]]);
eq('the slip shows one set of dates only when every room has them', [S.slipShared(SR), S.slipShared([sl('a', 'Studio', 1, 1), sl('b', 'Studio', 1, 1, { out: '2026-12-14', nights: 5 })])], [{ in: '2026-12-09', out: '2026-12-12', nights: 3 }, null]);
eq('the same nights everywhere is not mixed', S.quote([{ type: 'Studio', qty: 1, mode: 'percent', value: '', nights: '3' }, { type: 'Apartment', qty: 1, mode: 'percent', value: '' }], TY, 3).mixed, false);
eq('nights that are zero, fractional or past 90 are not usable', ['0', '1.5', '91', 'abc'].map((n) => S.quote([{ type: 'Studio', qty: 1, mode: 'percent', value: '', nights: n }], TY, 3).ok), [false, false, false, false]);
const G = [stay({ id: 'a', groupId: 'g', total: 1000, paid: 1000 }), stay({ id: 'b', groupId: 'g', total: 500, paid: 175 }), stay({ id: 'c', total: 9 }), stay({ id: 'd', groupId: 'h', total: 9 })];
eq('rooms booked together are found, others are not', S.group(G[1], G).map((x) => x.id), ['b', 'a']);
eq('a single room is a group of one', S.group(G[2], G).map((x) => x.id), ['c']);
eq('the money of the whole booking', S.money(S.group(G[0], G)), { total: 1500, paid: 1175, balance: 325 });
const desk = { role: 'staff', email: 'desk@h.com' };
eq('front desk undoes only their own payment of today; a manager any', [S.canUndo({ by: 'desk@h.com', day: T }, desk, T), S.canUndo({ by: 'desk@h.com', day: '2026-11-23' }, desk, T), S.canUndo({ by: 'other@h.com', day: T }, desk, T), S.canUndo({ by: '', day: T }, desk, T), S.canUndo({ by: 'x@h.com', day: '2026-01-01' }, { role: 'manager' }, T)], [true, false, false, false, true]);

// the stay code note
eq('a guest on Telegram is told when the code arrives', S.note(stay({ linked: true })).tone, 'info');
eq('demo stays without a "linked" flag count as on Telegram', S.note(stay({})).tone, 'info');
eq('a phone booking is warned there is no code, with its reference', [S.note(stay({ linked: false, ref: 'AL-1041' })).tone, /AL-1041/.test(S.note(stay({ linked: false, ref: 'AL-1041' })).text)], ['warn', true]);
eq('a finished stay says the code no longer works, even for a phone booking', S.note(stay({ linked: false, stage: 4 })).tone, 'done');

// the checklist
eq('a booked stay: first step "Now", the rest to do', S.steps(stay({ stage: 0 })).map((x) => x.state), ['now', 'todo', 'todo', 'todo', 'todo', 'todo']);
eq('in house: two done, "Checked in" is now', S.steps(stay({ stage: 2 })).map((x) => x.state), ['done', 'done', 'now', 'todo', 'todo', 'todo']);
eq('a thanked stay is finished: every step done, nothing "Now"', S.steps(stay({ stage: 5 })).map((x) => x.state), ['done', 'done', 'done', 'done', 'done', 'done']);
eq('step names and tags', [S.steps(stay({ stage: 3 }))[3].label, S.steps(stay({ stage: 3 }))[3].tag, S.steps(stay({ stage: 3 }))[0].tag, S.steps(stay({ stage: 3 }))[5].tag], ['Checkout reminder', 'Now', 'Done', '']);
eq('six steps, in the journey order', S.STEPS, ['Booked', 'Reminder sent', 'Checked in', 'Checkout reminder', 'Checked out', 'Thanked']);

// selection and arrow keys
const ids = ['a', 'b', 'c'];
eq('down moves to the next stay', S.neighbour(ids, 'a', 1), 'b');
eq('up from the first stays on the first', S.neighbour(ids, 'a', -1), 'a');
eq('down from the last stays on the last', S.neighbour(ids, 'c', 1), 'c');
eq('an unknown selection goes to the first stay', S.neighbour(ids, 'zzz', 1), 'a');
eq('an empty list has no neighbour', S.neighbour([], 'a', 1), null);
eq('the selection stays when it is still listed', S.keepSelection(ids, 'b'), 'b');
eq('a filtered-out selection falls back to the first listed stay', S.keepSelection(['x', 'y'], 'b'), 'x');
eq('nothing listed means nothing selected', S.keepSelection([], 'b'), null);

// the hotel's checkout time, read from free text (the same table is used on the bot's side)
const TIMES = [['12:00 noon', 720], ['12:00 PM', 720], ['12 noon', 720], ['noon', 720], ['midday', 720], ['', 720], [undefined, 720], ['11am', 660], ['11:00 AM', 660], ['11.30 a.m.', 690],
  ['2pm', 840], ['2:30 PM', 870], ['12:00 AM', 0], ['12:30 PM', 750], ['12:30 AM', 30], ['10:30', 630], ['25:00', 720], ['9:99', 720], ['by 12:00 noon', 720], ['Checkout is 1 PM', 780]];
eq('checkout times in free text are read correctly', TIMES.map(([t]) => S.deadlineMinutes(t)), TIMES.map(([, m]) => m));
eq('"HH:MM" from the dashboard clock becomes minutes', [S.minutesOf('12:30'), S.minutesOf('02:05'), S.minutesOf(''), S.minutesOf('x')], [750, 125, 0, 0]);

// who is overdue: checked in and past the checkout time (plus 30 minutes), or still checked in after the checkout day
const OD = (o, now, deadline = 720, today = T) => S.overdue(stay(o), today, now, deadline);
eq('not overdue until 30 minutes after the checkout time (12:29 no, 12:30 yes)', [OD({ stage: 2, out: T }, 749), OD({ stage: 2, out: T }, 750)], [false, true]);
eq('a guest who was sent the checkout reminder (stage 3) is overdue too', OD({ stage: 3, out: T }, 800), true);
eq('a stay that has not checked in is never "overdue for checkout"', [OD({ stage: 0, out: T }, 900), OD({ stage: 1, out: T }, 900)], [false, false]);
eq('a guest already checked out or thanked is not overdue', [OD({ stage: 4, out: T }, 900), OD({ stage: 5, out: T }, 900)], [false, false]);
eq('still checked in after the checkout DAY is overdue at any time of day', OD({ stage: 2, out: '2026-11-23' }, 60), true);
eq('leaving tomorrow is not overdue', OD({ stage: 2, out: '2026-11-25' }, 900), false);
eq('an 11am hotel flags at 11:30, not before', [OD({ stage: 2, out: T }, 689, 660), OD({ stage: 2, out: T }, 690, 660)], [false, true]);
eq('the grace is 30 minutes', S.GRACE, 30);

// the order of the Bookings list
const L = (o) => Object.assign({ stage: 0, in: T, out: '2026-11-25', created: '' }, o);
eq('each stay lands in its section', [L({}), L({ stage: 2 }), L({ in: '2026-11-20' }), L({ in: '2026-12-01' }), L({ stage: 4 })].map((x) => S.shelf(x, T, false)), ['arriving', 'inhouse', 'missed', 'coming', 'done']);
eq('past check-out is its own section, but never once checked out', [S.shelf(L({ stage: 2 }), T, true), S.shelf(L({ stage: 4 }), T, true)], ['overdue', 'done']);
eq('today first: arrivals (newest booking on top), in house, coming up, then checked out with the latest first', [
  L({ id: 'old-done', stage: 4, out: '2026-11-10' }), L({ id: 'later', in: '2026-12-01' }), L({ id: 'early', created: '2026-11-24T08:00:00Z' }), L({ id: 'house', stage: 2, in: '2026-11-22' }),
  L({ id: 'just-booked', created: '2026-11-24T11:00:00Z' }), L({ id: 'new-done', stage: 5, out: '2026-11-23' }),
].sort(S.todayFirst(T, () => false)).map((x) => x.id), ['just-booked', 'early', 'house', 'later', 'new-done', 'old-done']);
eq('newest booking sorts by when it was made, not by check-in', [L({ id: 'a', in: T, created: '2026-11-01T08:00:00Z' }), L({ id: 'b', in: '2026-12-30', created: '2026-11-24T08:00:00Z' })].sort(S.newest).map((x) => x.id), ['b', 'a']);

// room numbers: who holds which on the nights asked for
const RB = [
  { id: 'a', roomNo: '221', status: 'checked_in', in: '2026-11-23', out: '2026-11-26', guest: 'Ada Obi' },
  { id: 'b', roomNo: '222', status: 'booked', in: '2026-11-26', out: '2026-11-28', guest: 'Bola Ade' },
  { id: 'c', roomNo: '223', status: 'checked_out', in: '2026-11-23', out: '2026-11-26', guest: 'Chi Eze' },
  { id: 'd', roomNo: '224', status: 'checked_in', in: '2026-11-22', out: T, guest: 'Dee Dan' },
];
const rs = (ci, co, skip) => S.roomState(['221', '222', '223', '224'], RB, ci, co, skip).map((x) => x.taken ? 'taken:' + x.guest : x.leaving ? 'leaving:' + x.leaving : 'free');
eq('tonight: the guest in house holds it, a later booking and a finished stay do not, a guest due out is leaving', rs(T, '2026-11-25'), ['taken:Ada Obi', 'free', 'free', 'leaving:Dee Dan']);
eq('a longer stay meets the later booking', rs(T, '2026-11-27'), ['taken:Ada Obi', 'taken:Bola Ade', 'free', 'leaving:Dee Dan']);
eq('arriving the day a guest in house leaves is allowed, and says they are leaving', rs('2026-11-26', '2026-11-27')[0], 'leaving:Ada Obi');
eq('a stay does not block itself', rs(T, '2026-11-25', 'a')[0], 'free');
eq('no numbers, no tiles', S.roomState(undefined, RB, T, '2026-11-25'), []);

console.log(`\n${n - fails}/${n} passed`);
process.exit(fails ? 1 : 0);
