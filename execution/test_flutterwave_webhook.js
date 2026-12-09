// Tests for the pure part of supabase/functions/flutterwave-webhook/index.ts:  node execution/test_flutterwave_webhook.js
const fs = require('fs');
const path = require('path');
const src = fs.readFileSync(path.join(__dirname, '..', 'supabase', 'functions', 'flutterwave-webhook', 'index.ts'), 'utf8');
const pure = src.slice(src.indexOf('// ---- pure:start'), src.indexOf('// ---- pure:end'));
const { readCharge } = new Function(pure + '\nreturn { readCharge };')();

let pass = 0, fail = 0;
const eq = (name, got, want) => {
  if (JSON.stringify(got) === JSON.stringify(want)) pass += 1;
  else { fail += 1; console.log('FAIL ' + name + ': ' + JSON.stringify(got) + ' != ' + JSON.stringify(want)); }
};

// the shape in Flutterwave's documentation
eq('a successful card charge', readCharge({ event: 'charge.completed', data: { id: 285959875, tx_ref: 'demo-abc', amount: 100, currency: 'NGN', status: 'successful', customer: { name: 'Yemi Desola', phone_number: null, email: 'x' } } }),
  { id: '285959875', ref: 'demo-abc', amount: 100, currency: 'NGN', status: 'successful', name: 'Yemi Desola', phone: '' });
eq('the older flat shape', readCharge({ 'event.type': 'CARD_TRANSACTION', id: 7, txRef: 'demo-old', amount: '61500', currency: 'ngn', status: 'successful', customer: { fullName: 'Ada', phone: '0800' } }),
  { id: '7', ref: 'demo-old', amount: 61500, currency: 'NGN', status: 'successful', name: 'Ada', phone: '0800' });
eq('a payout is not a charge', readCharge({ event: 'transfer.completed', data: { id: 1, reference: 'r', amount: 5000, status: 'SUCCESSFUL' } }), null);
eq('no reference', readCharge({ event: 'charge.completed', data: { id: 1, amount: 5 } }), null);
eq('no amount', readCharge({ event: 'charge.completed', data: { id: 1, tx_ref: 'a', amount: 'lots' } }), null);
eq('rubbish', [readCharge(null), readCharge('hello'), readCharge({})], [null, null, null]);
eq('long values are cut', readCharge({ data: { id: 1, tx_ref: 'x'.repeat(200), amount: 1 } }).ref.length, 80);

console.log(`\n${pass}/${pass + fail} passed`);
process.exit(fail ? 1 : 0);
