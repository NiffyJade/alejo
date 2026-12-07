// Offline test of how the Telegram bot handles "show me a picture". Run: node execution/telegram_booking_js/test_photos.js
const fs = require('fs'), path = require('path'), assert = require('assert');
const load = (f) => fs.readFileSync(path.join(__dirname, f), 'utf8').replace('// __LANG__', fs.readFileSync(path.join(__dirname, 'lang.js'), 'utf8')).replace(/__MODEL__/g, 'm');
function run(file, nodes, input) {
  const wrap = (list) => ({ first: () => ({ json: list[0] }), all: () => list.map((j) => ({ json: j })) });
  const $ = (name) => { if (!(name in nodes)) throw new Error('no node ' + name); return wrap(nodes[name]); };
  return new Function('$', '$input', load(file))($, wrap(input)).map((i) => i.json);
}
const PICS = ['Gym', 'Pool', 'Suite'];
function turn(say, llm, { photos = PICS, open = [] } = {}) {
  const ctx = { chat_id: 1, text: say, from_name: 'Ada', guest_id: '', guest_name: '', guest_phone: '', booking_id: null, room: '',
    today: new Date().toISOString().slice(0, 10), rooms: [{ name: 'Suite', rate: 95000 }], draft: {}, hotel: 'H', open_items: open, services: [], photos };
  const ai = { message: { content: [{ type: 'text', text: JSON.stringify({ intent: 'other', can_answer: true, notify_staff: false, answer: '', ...llm }) }] } };
  const parsed = run('parse_ai.js', { 'Build prompt': [ctx] }, [ai]);
  const plan = run('plan_booking.js', { 'Parse AI': parsed }, parsed);
  return run('compose_reply.js', { 'Plan booking': plan }, [])[0];
}
const prompt = (photos) => run('build_prompt.js', { 'Load context': [{ photos }], Classify: [{ chat_id: 1, text: 'hi', hotel: { name: 'H' } }] }, [{}])[0];
let n = 0; const ok = (name, fn) => { fn(); n++; console.log('ok -', name); };

ok('asking to see the pool: a short line, the pool pictures, no staff', () => {
  const o = turn('show me the pool', { wants_photo: true, photos: ['pool'] });
  assert.deepStrictEqual([o.reply, o.photos, o.escalate], ['Here you go.', ['Pool'], false]);
});
ok('it works even when the model says it cannot answer', () => {
  const o = turn('picture of the gym abeg', { can_answer: false, wants_photo: true, photos: ['Gym'] });
  assert.deepStrictEqual([o.reply, o.escalate, o.photos], ['See am here o.', false, ['Gym']]);
});
ok('something with no picture: say so, never describe it', () => {
  const o = turn('show me the helipad', { wants_photo: true, photos: ['Helipad'], answer: 'It is on the roof.' });
  assert.deepStrictEqual([o.reply, o.photos, o.escalate], ["Sorry, I don't have a picture of that yet. I can show you: Gym, Pool, Suite.", [], false]);
});
ok('a complaint still goes to staff', () => {
  const o = turn('the AC in my room is broken', { notify_staff: true, kind: 'complaint', category: 'maintenance' });
  assert(o.escalate && o.photos.length === 0 && /logged this/.test(o.reply));
});
ok('an emergency never turns into pictures', () => {
  const o = turn('there is a fire, see', { wants_photo: true, photos: ['Pool'], notify_staff: true });
  assert(o.photos.length === 0 && o.escalate && /112/.test(o.reply));
});
ok('an ordinary answer is unchanged', () => {
  const o = turn('what time is check-in?', { answer: '2 PM.' });
  assert.deepStrictEqual([o.reply, o.photos, o.escalate], ['2 PM.', [], false]);
});
ok('a hotel with no pictures: the prompt and the behaviour are as before', () => {
  assert(!/PICTURES|wants_photo/.test(prompt([]).body.messages[0].content));
  const o = turn('can I see the pool?', { can_answer: false, notify_staff: true, wants_photo: true }, { photos: [] });
  assert(o.escalate && o.photos.length === 0 && /checking with our team/.test(o.reply));
});
ok('with pictures, the model is told what they are', () => {
  const s = prompt(PICS).body.messages[0].content;
  assert(s.includes('PICTURES: Gym, Pool, Suite') && s.includes('"photos": []') && prompt(PICS).photos.length === 3);
});
console.log(n + ' tests passed');
