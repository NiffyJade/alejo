// Offline test of questions asked in the staff group: which messages count (classify.js) and how the answer is laid out (staff_answer.js).
// Run: node execution/telegram_booking_js/test_staff_question.js
const fs = require('fs'), path = require('path'), assert = require('assert');
const src = (f) => fs.readFileSync(path.join(__dirname, f), 'utf8');
const wrap = (j) => ({ first: () => ({ json: j }) });
const classify = (u) => new Function('$input', src('classify.js'))(wrap(u))[0].json;
const hotel = { staff_chat_id: -100500, bot_username: 'BrightBot' };
const staff = (text, extra = {}) => ({ hotel, message: { message_id: 9, chat: { id: -100500, type: 'supergroup' }, from: { first_name: 'Tolani', last_name: 'A' }, text, ...extra } });
const asked = (text) => { const r = classify(staff(text)); return r.type === 'staff_question' ? [r.kind, r.question] : r.type; };
let n = 0; const ok = (name, fn) => { fn(); n++; console.log('ok -', name); };

ok('/report and its friends give the report, with or without the bot name', () => {
  for (const t of ['/report', '/today', '/summary', '/digest', '/report@BrightBot', '/REPORT@brightbot']) assert.deepStrictEqual(asked(t), ['report', ''], t);
});
ok('/ask, a mention and "Alejo," carry a question', () => {
  assert.deepStrictEqual(asked('/ask who is booked in today?'), ['ask', 'who is booked in today?']);
  assert.deepStrictEqual(asked('/ask@BrightBot how many rooms are free'), ['ask', 'how many rooms are free']);
  assert.deepStrictEqual(asked('@BrightBot who is in house?'), ['ask', 'who is in house?']);
  assert.deepStrictEqual(asked('who is in house? @brightbot'), ['ask', 'who is in house?']);
  assert.deepStrictEqual(asked('Alejo, who arrives tomorrow?'), ['ask', 'who arrives tomorrow?']);
  assert.deepStrictEqual(asked('alejo who is booked in'), ['ask', 'who is booked in']);
});
ok('a report asked in words is the report; a bare call for help is help', () => {
  assert.deepStrictEqual(asked('Alejo, report'), ['report', 'report']);
  assert.deepStrictEqual(asked("@BrightBot today's report?"), ['report', "today's report?"]);
  assert.deepStrictEqual(asked('/help'), ['help', '']);
  assert.deepStrictEqual(asked('/ask'), ['help', '']);
  assert.deepStrictEqual(asked('@BrightBot'), ['help', '']);
});
ok('ordinary staff chat, other bots and other groups are left alone', () => {
  for (const t of ['Who has the keys for 204?', 'Alejandro is on break', 'report to me later', '/report@SomeOtherBot', '/restart', '#kb the pool opens at 8']) assert.strictEqual(asked(t), 'ignore', t);
  const other = { hotel, message: { message_id: 3, chat: { id: -999, type: 'supergroup' }, text: '/report' } };
  assert.notStrictEqual(classify(other).type, 'staff_question');
});
ok('a reply to a guest alert is still a staff reply, even if it says "alejo"', () => {
  const r = classify(staff('Alejo is on the way', { reply_to_message: { message_id: 4 } }));
  assert.strictEqual(r.type, 'staff_reply');
});
ok('a private chat is never treated as a staff question', () => {
  const r = classify({ hotel, message: { message_id: 3, chat: { id: 77, type: 'private' }, text: '/report' } });
  assert.notStrictEqual(r.type, 'staff_question');
});

const format = (input, cls) => new Function('$', '$input', src('staff_answer.js'))((name) => ({ first: () => ({ json: cls }) }), wrap(input))[0].json;
const C = { type: 'staff_question', kind: 'ask', message_id: 9, hotel };
ok('an answer: headings bold, items kept, text escaped, replying to the question', () => {
  const r = format({ answer: 'Arriving today (2 guests):\n• Ada Obi · 2 × Standard Room · in house\n• Tom <b>X</b> & Co · Suite · booked' }, C);
  assert.strictEqual(r.reply_to, 9);
  assert.strictEqual(r.text, '<b>Arriving today (2 guests):</b>\n• Ada Obi · 2 × Standard Room · in house\n• Tom &lt;b&gt;X&lt;/b&gt; &amp; Co · Suite · booked');
  assert.ok(!/<b>Tom/.test(r.text));
});
ok('the report: title and CAPITAL sections bold, blank lines kept', () => {
  const r = format({ chat_id: -100500, text: '☀️ BrightSide, Fri 18 Dec\n\nTODAY\nArriving: nobody\n\nLAST 24 HOURS\nNew bookings: none' }, { ...C, kind: 'report' });
  assert.strictEqual(r.text, '<b>☀️ BrightSide, Fri 18 Dec</b>\n\n<b>TODAY</b>\nArriving: nobody\n\n<b>LAST 24 HOURS</b>\nNew bookings: none');
});
ok('help names the commands and the bot; an error apologises and invents nothing', () => {
  const h = format({ type: 'staff_question', kind: 'help' }, { ...C, kind: 'help' });
  assert.ok(/\/report/.test(h.text) && /@BrightBot/.test(h.text) && /Alejo/.test(h.text), h.text);
  const e = format({ error: { message: 'boom' } }, C);
  assert.ok(/could not get that/.test(e.text) && !/boom/.test(e.text), e.text);
  assert.ok(/could not get that/.test(format({ answer: '   ' }, C).text));
});
ok('a long answer is cut under the Telegram limit', () => {
  assert.ok(format({ answer: 'x'.repeat(9000) }, C).text.length <= 3800);
});
console.log(n + ' staff question tests passed');
