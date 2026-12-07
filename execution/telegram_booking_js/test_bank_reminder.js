// Offline tests for the bank transfer reminder.  Run:  node execution/telegram_booking_js/test_bank_reminder.js
const fs = require('fs'), path = require('path'), assert = require('assert');
const src = fs.readFileSync(path.join(__dirname, 'bank_compose.js'), 'utf8');
const compose = json => new Function('$input', src)({ first: () => ({ json }) });
const row = (extra) => ({ reference: 'BANK-1', pay: 'bank_transfer', number: 1, hours: 4, name: 'Ada Obi', phone: '0800 000 0000', proof: 'https://x.test/p.png',
  rooms: '2 x Standard', check_in: '2030-03-04', check_out: '2030-03-06', amount: 160000, ...extra });
let n = 0;
const ok = (name, fn) => { fn(); n++; console.log('ok - ' + name); };

ok('nothing due, nothing sent', () => {
  assert.strictEqual(compose({ due: [] }).length, 0);
  assert.strictEqual(compose({}).length, 0);
});
ok('staff get who, what, how much, the receipt and what to do', () => {
  const t = compose({ due: [row()] })[0].json.text;
  for (const s of ['Ada Obi, 0800 000 0000', '2 x Standard, Mon 4 Mar to Wed 6 Mar, N160,000', 'Booked 4 hours ago', 'BANK-1',
    'https://x.test/p.png', 'Record payment', 'manager can cancel']) assert(t.includes(s), s + '\n' + t);
  assert(!t.includes('last reminder'));
});
ok('several go in one message and every reference is marked', () => {
  const out = compose({ due: [row(), row({ reference: 'BANK-2', name: 'Bola', proof: null, amount: 0, hours: 50, number: 3 })] });
  assert.strictEqual(out.length, 1);
  assert.deepStrictEqual(out[0].json.refs, ['BANK-1', 'BANK-2']);
  const t = out[0].json.text;
  assert(t.includes('Receipt: in the hotel email') && t.includes('Booked 2 days ago') && t.includes('last reminder') && !t.includes('N0'), t);
});
ok('each kind of payment says where to check it, and only the kinds present are mentioned', () => {
  const card = row({ reference: 'web-abc', pay: 'flutterwave', proof: null });
  const bankOnly = compose({ due: [row()] })[0].json.text, cardOnly = compose({ due: [card] })[0].json.text;
  assert(bankOnly.includes('bank account') && !bankOnly.includes('Flutterwave'), bankOnly);
  assert(cardOnly.includes('Online payment (Flutterwave), not checked') && cardOnly.includes('find the website ref in Flutterwave'), cardOnly);
  assert(!cardOnly.includes('bank account') && !cardOnly.includes('Receipt'), cardOnly);
  const both = compose({ due: [row(), card] })[0].json.text;
  assert(both.includes('bank account') && both.includes('in Flutterwave'), both);
});
console.log(`\n${n} bank reminder tests passed`);
