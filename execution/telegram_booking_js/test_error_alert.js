// Offline tests for the failure alert and the second-tap reply.  Run:  node execution/telegram_booking_js/test_error_alert.js
const fs = require('fs'), path = require('path'), assert = require('assert');
const read = f => fs.readFileSync(path.join(__dirname, f), 'utf8');
const run = (src, nodes, input, store) => new Function('$', '$input', '$getWorkflowStaticData', src)(
  n => ({ first: () => ({ json: nodes[n] }) }), { first: () => ({ json: input }) }, () => store);
const alert = (input, store = {}) => run(read('error_alert.js'), {}, input, store);
let n = 0;
const ok = (name, fn) => { fn(); n++; console.log('ok - ' + name); };
const fail = (message, step = 'Load draft (confirm)') => ({ workflow: { name: 'Bot' }, execution: { lastNodeExecuted: step, error: { message }, url: 'https://n8n.example/execution/1' } });

ok('the alert names the workflow, the step, the error and the run', () => {
  const t = alert(fail('connection refused'))[0].json.text;
  for (const s of ['Bot', 'Load draft (confirm)', 'connection refused', '/execution/1']) assert(t.includes(s), s);
});
ok('the relay secret, bot tokens and phone numbers or chat ids never reach Slack', () => {
  const t = alert(fail('404 https://x.supabase.co/functions/v1/telegram-proxy/S3cretValue/hotel/abc 123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsawQ chat 5551234567 phone +2348012345678'))[0].json.text;
  for (const s of ['S3cretValue', 'AAHdqTcv', '5551234567', '2348012345678']) assert(!t.includes(s), s);
});
ok('the same step failing again within 5 minutes is counted, not posted', () => {
  const store = {};
  assert.strictEqual(alert(fail('a'), store).length, 1);
  assert.strictEqual(alert(fail('a'), store).length, 0);
  assert.strictEqual(alert(fail('a'), store).length, 0);
  assert.strictEqual(alert(fail('b', 'Book room'), store).length, 1);
  store.sent['Bot | Load draft (confirm)'].at -= 6 * 60000;
  assert(/failed 2 more times/.test(alert(fail('a'), store)[0].json.text));
});
ok('a report with almost nothing in it still produces an alert', () => assert.strictEqual(alert({}).length, 1));

const result = (r, lang) => run(read('booking_result.js').replace('// __LANG__', () => read('lang.js')),
  { Classify: { chat_id: 1 }, 'Check confirm': { lang } }, r, {})[0].json;
ok('a second tap on Confirm says nothing new was booked and does not alert staff', () => {
  const en = result({ ok: false, reason: 'handled' }, 'en'), pcm = result({ ok: false, reason: 'handled' }, 'pcm');
  assert(/nothing new was booked/.test(en.text) && en.staff === '');
  assert(/no book another/.test(pcm.text) && pcm.staff === '');
});
ok('details that changed under the tap are explained, not reported as a failure', () => {
  const r = result({ ok: false, reason: 'changed' }, 'en');
  assert(/changed since that summary/.test(r.text) && r.staff === '');
});
console.log(`\n${n} error alert tests passed`);
