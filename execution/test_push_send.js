// Tests the pure part of supabase/functions/push-send (what a notification says and who gets it).
//   node execution/test_push_send.js
const fs = require("fs"), path = require("path"), assert = require("assert");
const src = fs.readFileSync(path.join(__dirname, "..", "supabase", "functions", "push-send", "index.ts"), "utf8");
const block = src.split("// ---- pure:start")[1].split("// ---- pure:end")[0];
const { compose, devicesFor, forDevice } = new Function("//" + block + "\nreturn { compose, devicesFor, forDevice };")();

let n = 0;
const test = (name, fn) => { fn(); n++; console.log("ok", name); };
const b = (o) => ({ group_id: "g1", guest: "Big\nCompany", room_type: "Studio", room_number: null, check_in: "2026-12-16", check_out: "2026-12-18", source: "walk-in", ...o });
const ev = (id, o) => ({ id, hotel_id: "h", kind: "booking", sub: "booked", booking_id: "b" + id, actor: null, booking: b(), ...o });

test("rooms of one booking are one notification", () => {
  const { notes } = compose([ev(1), ev(2), ev(3)]);
  assert.strictEqual(notes.length, 1);
  assert.deepStrictEqual(notes[0].ids, [1, 2, 3]);
  assert.strictEqual(notes[0].payload.title, "New booking · Walk-in");
  assert.strictEqual(notes[0].payload.body, "Big Company · 3 rooms · Wed 16 Dec to Fri 18 Dec");
});
test("check-in and check-out are separate and worded for it", () => {
  const one = b({ group_id: null, room_number: "204" });
  const { notes } = compose([ev(1, { sub: "checked_in", booking: one }), ev(2, { sub: "checked_out", booking: one, booking_id: "b1" })]);
  assert.deepStrictEqual(notes.map((x) => x.payload.body), ["Big Company · Studio, room 204 · until Fri 18 Dec", "Big Company · Studio, room 204"]);
});
test("a guest past checkout time", () => {
  const one = b({ group_id: null, room_number: "204" });
  const { notes } = compose([ev(1, { sub: "overdue", booking: one })]);
  assert.strictEqual(notes[0].payload.title, "⏰ Past checkout time");
  assert.strictEqual(notes[0].payload.body, "Big Company · Studio, room 204 · still checked in");
  assert.strictEqual(notes[0].payload.url, "/app/bookings.html");
  assert.strictEqual(compose([ev(2, { sub: "overdue" }), ev(3, { sub: "overdue" })]).notes[0].payload.body, "Big Company · 2 rooms · still checked in");
});
test("a deleted booking is closed without sending", () => {
  const r = compose([ev(1, { booking: null })]);
  assert.deepStrictEqual([r.notes.length, r.dropped], [0, [1]]);
});

const subs = [
  { id: 1, hotel_id: "h", email: "desk@x.co", kinds: ["booking", "chat"], manager: false },
  { id: 2, hotel_id: "h", email: "boss@x.co", kinds: ["booking", "chat", "payment"], manager: true },
  { id: 3, hotel_id: "other", email: "boss@x.co", kinds: ["booking"], manager: true },
];
const ids = (note) => devicesFor(note, subs).map((s) => s.id);
test("only that hotel, only the kinds asked for, not the one who did it", () => {
  assert.deepStrictEqual(ids({ hotel_id: "h", kind: "booking" }), [1, 2]);
  assert.deepStrictEqual(ids({ hotel_id: "h", kind: "booking", actor: "Desk@X.co" }), [2]);
  assert.deepStrictEqual(ids({ hotel_id: "h", kind: "payment" }), [2]);
  assert.deepStrictEqual(ids({ hotel_id: "h", kind: "request" }), []);
});
test("manager-only lines skip the front desk; a test goes to its one device", () => {
  assert.deepStrictEqual(ids({ hotel_id: "h", kind: "chat", managers: true }), [2]);
  assert.deepStrictEqual(ids({ hotel_id: "h", kind: "chat" }), [1, 2]);
  assert.deepStrictEqual(ids({ hotel_id: "h", kind: "test", target: 1 }), [1]);
});
test("a device on several hotels is told which one", () => {
  const note = { payload: { title: "New booking", body: "x" } };
  assert.strictEqual(forDevice(note, { hotel_name: "Dee Rocket" }).title, "Dee Rocket: New booking");
  assert.strictEqual(forDevice(note, {}).title, "New booking");
});
console.log(n + " tests passed");
