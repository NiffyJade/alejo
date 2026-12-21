/* Sample data for the Alejo staff dashboard (BrightSide Hotel, Lagos).
   It is a night shift: Tuesday 27 October 2026, 2:31 AM. Every total is computed from the rows. */
(function () {
  'use strict';
  const NOW = { date: '2026-10-27', time: '02:31', label: 'Tue 27 Oct, 2:31 AM' };
  const RATES = { Standard: 35000, Deluxe: 55000, Suite: 95000 };      // naira per night (sample)
  const STAGES = ['Booked', 'Reminded', 'Checked in', 'Checkout reminder', 'Checked out', 'Thanked'];
  const STAGE_WORD = ['Booked', 'Reminder sent', 'In house', 'Checkout due', 'Checked out', 'Thanked'];

  const day = (s) => Date.UTC(+s.slice(0, 4), +s.slice(5, 7) - 1, +s.slice(8, 10)) / 86400000;
  const nights = (b) => day(b.out) - day(b.in);
  const total = (b) => nights(b) * RATES[b.type];
  const fmtDay = (s) => new Date(s + 'T00:00:00Z').toLocaleDateString('en-GB', { day: 'numeric', month: 'short', timeZone: 'UTC' });
  const NGN = new Intl.NumberFormat('en-NG', { style: 'currency', currency: 'NGN', maximumFractionDigits: 0 });
  const KOBO = new Intl.NumberFormat('en-NG', { style: 'currency', currency: 'NGN', minimumFractionDigits: 2, maximumFractionDigits: 2 });
  const naira = (n) => (Math.round(Number(n) * 100) % 100 ? KOBO : NGN).format(n);   // kobo only when there is some

  // stage: 0 booked, 1 reminder sent, 2 checked in, 3 checkout reminder sent, 4 checked out, 5 thanked
  const bookings = [
    { id: 'b1',  ref: 'AL-1031', code: '482913', guest: 'Folake Johnson',  room: '208', type: 'Deluxe',   in: '2026-10-26', out: '2026-10-28', src: 'Telegram', stage: 2, note: 'Checked in 26 Oct, 3:20 PM' },
    { id: 'b2',  ref: 'AL-1038', code: '913562', guest: 'Chinedu Okafor',  room: '301', type: 'Suite',    in: '2026-10-27', out: '2026-10-29', src: 'Telegram', stage: 1, note: 'Reminder sent 26 Oct, 10:00 AM' },
    { id: 'b3',  ref: 'AL-1027', code: '621047', guest: 'Amina Bello',     room: '112', type: 'Standard', in: '2026-10-26', out: '2026-10-27', src: 'Telegram', stage: 3, note: 'Checkout reminder at 8:00 AM' },
    { id: 'b4',  ref: 'AL-1042', guest: 'Tolu Adeyemi',    room: '204', type: 'Deluxe',   in: '2026-10-28', out: '2026-10-30', src: 'Phone',    stage: 0, note: 'Booked by phone 26 Oct, 9:48 PM', linked: false },
    { id: 'b5',  ref: 'AL-1043', guest: 'Emeka Nwosu',     room: '115', type: 'Standard', in: '2026-10-29', out: '2026-10-31', src: 'Phone',    stage: 0, note: 'Booked by phone 26 Oct, 10:10 PM', linked: false },
    { id: 'b6',  ref: 'AL-1019', guest: 'Hauwa Ibrahim',   room: '305', type: 'Suite',    in: '2026-10-25', out: '2026-10-27', src: 'Telegram', stage: 3, note: 'Checkout reminder at 8:00 AM' },
    { id: 'b7',  ref: 'AL-1044', guest: 'Segun Balogun',   room: '210', type: 'Deluxe',   in: '2026-10-30', out: '2026-11-01', src: 'Phone',    stage: 0, note: 'Booked by phone 26 Oct, 6:30 PM', linked: false },
    { id: 'b8',  ref: 'AL-1040', guest: 'Ngozi Eze',       room: '109', type: 'Standard', in: '2026-10-27', out: '2026-10-29', src: 'Telegram', stage: 1, note: 'Reminder sent 26 Oct, 10:00 AM' },
    { id: 'b9',  ref: 'AL-1025', code: '305118', guest: 'Ibrahim Danjuma', room: '302', type: 'Suite',    in: '2026-10-26', out: '2026-10-29', src: 'Telegram', stage: 2, note: 'Checked in 26 Oct, 1:05 PM' },
    { id: 'b10', ref: 'AL-1041', guest: 'Blessing Okoro',  room: '118', type: 'Standard', in: '2026-10-27', out: '2026-10-28', src: 'Phone',    stage: 0, note: 'Booked by phone today, 12:55 AM', linked: false },
    { id: 'b11', ref: 'AL-1018', guest: 'Kunle Adebayo',   room: '211', type: 'Deluxe',   in: '2026-10-25', out: '2026-10-27', src: 'Telegram', stage: 3, note: 'Checkout reminder at 8:00 AM' },
    { id: 'b12', ref: 'AL-1045', guest: 'Adaeze Obi',      room: '101', type: 'Standard', in: '2026-10-31', out: '2026-11-02', src: 'Phone',    stage: 0, note: 'Booked by phone 25 Oct, 4:40 PM', linked: false },
    { id: 'b13', ref: 'AL-1009', code: '208836', guest: 'Musa Garba',      room: '206', type: 'Deluxe',   in: '2026-10-24', out: '2026-10-26', src: 'Telegram', stage: 5, note: 'Thank-you sent 26 Oct, 12:20 PM' },
    { id: 'b14', ref: 'AL-1029', code: '770254', guest: 'Funmi Ajayi',     room: '110', type: 'Standard', in: '2026-10-26', out: '2026-10-27', src: 'Telegram', stage: 2, note: 'Late checkout agreed, until 2 PM' },
  ];
  const HUES = [212, 18, 152, 332, 58, 268, 100, 0, 190, 298, 38, 240, 128, 352];
  bookings.forEach((b, i) => { b.hue = HUES[i % HUES.length]; b.nights = nights(b); b.total = total(b); });
  const byGuest = Object.fromEntries(bookings.map((b) => [b.guest, b]));

  // conversations: role is guest | ai | staff | note
  const conversations = [
    { id: 'c1', guest: 'Folake Johnson', ch: 'Telegram', ago: '17 min', unread: true, status: 'needs', kind: 'question', topic: 'Asked about a helipad', lang: 'English',
      suggest: 'No helipad, Ma. Free parking though.',
      why: 'Not in your facts, so the AI held it instead of guessing.',
      msgs: [
        { r: 'guest', t: '2:14 AM', x: 'Do you have a helipad?' },
        { r: 'note', t: '2:14 AM', x: 'Not in your facts. The AI held it instead of guessing.' },
        { r: 'ai', t: '2:14 AM', x: "Thanks for your message. I'm checking with our team and will get back to you here shortly." },
        { r: 'note', t: '2:14 AM', x: 'Sent to BrightSide Staff. Waiting for a reply.' },
      ] },
    { id: 'c2', guest: 'Chinedu Okafor', ch: 'Telegram', ago: '33 min', unread: true, status: 'needs', kind: 'request', category: 'booking', topic: 'Wants to extend to Friday', lang: 'English',
      suggest: 'Good evening, Mr Okafor. Yes, Suite 301 is free until Friday. I have extended your booking.',
      why: 'A booking change needs a person.',
      msgs: [
        { r: 'guest', t: '1:58 AM', x: 'Good evening. I arrive later today. Please can I extend my booking to Friday?' },
        { r: 'note', t: '1:58 AM', x: 'A booking change needs staff. Alert sent.' },
        { r: 'ai', t: '1:58 AM', x: "Thanks, I've passed this to our team and they will confirm here. Please keep this chat open." },
      ] },
    { id: 'c3', guest: 'Ngozi Eze', ch: 'Telegram', ago: '11 min', unread: true, status: 'needs', topic: 'Asked for the Wi-Fi password', lang: 'Pidgin',
      suggest: '', fact: 'WIFI_PASSWORD',
      why: 'The Wi-Fi password is not filled in, so that answer is switched off.',
      msgs: [
        { r: 'guest', t: '2:20 AM', x: 'abeg wetin be the wifi password' },
        { r: 'note', t: '2:20 AM', x: 'Wi-Fi password is not filled in under Facts. The answer is held back.' },
        { r: 'ai', t: '2:20 AM', x: "Thanks for your message. I'm checking with our team and will get back to you here shortly." },
      ] },
    { id: 'c4', guest: 'Tolu Adeyemi', ch: 'Phone', ago: '4 h', unread: false, status: 'waiting', topic: 'Booked by phone, not on Telegram yet', lang: 'Nigerian English',
      msgs: [
        { r: 'note', t: '26 Oct, 9:48 PM', x: 'Phone call, 3 min 12 s, from +234 803 000 0000 (sample).' },
        { r: 'ai', t: '9:51 PM', x: 'Booked. Deluxe room, 28 to 30 October, 2 nights, estimated total ₦110,000. Reference AL-1042.' },
        { r: 'note', t: '9:51 PM', x: 'Asked the caller to open Telegram and share their number so the stay links up.' },
      ] },
    { id: 'c5', guest: 'Amina Bello', ch: 'Telegram', ago: '1 h', unread: false, status: 'ai', topic: 'Asked the checkout time', lang: 'English',
      msgs: [
        { r: 'guest', t: '1:25 AM', x: 'What time is checkout?' },
        { r: 'ai', t: '1:25 AM', x: 'Checkout is by 12:00 noon. If you need more time, let us know and we will check what is possible.' },
      ] },
    { id: 'c6', guest: 'Ibrahim Danjuma', ch: 'Telegram', ago: '3 h', unread: false, status: 'ai', topic: 'Asked about parking', lang: 'English',
      msgs: [
        { r: 'guest', t: '11:40 PM', x: 'Is there parking for my car?' },
        { r: 'ai', t: '11:40 PM', x: 'Guest parking is available on site, subject to space. Please give the front desk your vehicle details on arrival.' },
      ] },
    { id: 'c7', guest: 'Blessing Okoro', ch: 'Phone', ago: '1 h', unread: false, status: 'waiting', topic: 'Booked by phone for tonight', lang: 'Nigerian English',
      msgs: [
        { r: 'note', t: '12:55 AM', x: 'Phone call, 2 min 40 s, from +234 805 000 0000 (sample).' },
        { r: 'ai', t: '12:58 AM', x: 'Booked. Standard room, tonight 27 to 28 October, 1 night, estimated total ₦35,000. Reference AL-1041.' },
        { r: 'note', t: '12:58 AM', x: 'Waiting for the guest to share their number in Telegram.' },
      ] },
    { id: 'c8', guest: 'Kunle Adebayo', ch: 'Telegram', ago: '4 h', unread: false, status: 'waiting', topic: 'Airport ride at 6', lang: 'English',
      msgs: [
        { r: 'guest', t: '10:10 PM', x: 'Can I get a ride to the airport tomorrow at 6?' },
        { r: 'ai', t: '10:10 PM', x: 'Yes, we can arrange airport pickup. Send us your flight number, arrival time and number of passengers. The front desk will confirm the exact price when you book.' },
        { r: 'note', t: '10:10 PM', x: 'Waiting on the guest for a flight number.' },
      ] },
    { id: 'c9', guest: 'Funmi Ajayi', ch: 'Telegram', ago: '5 h', unread: false, status: 'done', kind: 'request', category: 'other', resolvedIn: 25, topic: 'Late checkout, agreed', lang: 'English',
      msgs: [
        { r: 'guest', t: '9:05 PM', x: 'Late checkout please, my flight is in the evening.' },
        { r: 'ai', t: '9:05 PM', x: "Thanks. Late checkout depends on whether the room is needed. I've asked our team." },
        { r: 'staff', t: '9:30 PM', x: 'Late checkout until 2 PM is approved, Ma. No charge.', by: 'Tunde B.' },
        { r: 'guest', t: '9:32 PM', x: 'Thank you so much!' },
      ] },
    { id: 'c10', guest: 'Emeka Nwosu', ch: 'Phone', ago: '5 h', unread: false, status: 'waiting', topic: "Hasn't linked Telegram", lang: 'Pidgin',
      msgs: [
        { r: 'note', t: '26 Oct, 10:10 PM', x: 'Phone call, 4 min 05 s, from +234 701 000 0000 (sample).' },
        { r: 'ai', t: '10:14 PM', x: 'Booked. Standard room, 29 to 31 October, 2 nights, estimated total ₦70,000. Reference AL-1043.' },
      ] },
    { id: 'c11', guest: 'Hauwa Ibrahim', ch: 'Telegram', ago: 'Yesterday', unread: false, status: 'done', topic: 'Thanked us', lang: 'English',
      msgs: [
        { r: 'guest', t: '6:20 PM', x: 'Thank you, the stay has been lovely.' },
        { r: 'ai', t: '6:20 PM', x: 'You are most welcome, Ma. Let us know if you need anything before checkout.' },
      ] },
    { id: 'c12', guest: 'Segun Balogun', ch: 'Phone', ago: 'Yesterday', unread: false, status: 'waiting', topic: 'Booked by phone', lang: 'Nigerian English',
      msgs: [
        { r: 'note', t: '26 Oct, 6:30 PM', x: 'Phone call, 3 min 50 s, from +234 809 000 0000 (sample).' },
        { r: 'ai', t: '6:34 PM', x: 'Booked. Deluxe room, 30 October to 1 November, 2 nights, estimated total ₦110,000. Reference AL-1044.' },
      ] },
    { id: 'c13', guest: 'Ibrahim Danjuma', ch: 'Telegram', ago: '48 min', unread: true, status: 'needs', kind: 'complaint', category: 'maintenance', owner: 'Tunde B.', chased: 2, topic: 'AC in Suite 302 is not cooling', lang: 'English',
      suggest: "Sorry about that, Sir. Maintenance is on the way to Suite 302 now.",
      why: 'A repair needs a person. Alejo has re-alerted your staff group once.',
      msgs: [
        { r: 'guest', t: '1:43 AM', x: "The AC in my room isn't working and it's very hot." },
        { r: 'note', t: '1:43 AM', x: 'Logged as a maintenance complaint. Alert sent to the staff group.' },
        { r: 'ai', t: '1:43 AM', x: "I'm sorry about that. I have logged this with our maintenance team and they will update you here." },
        { r: 'note', t: '2:13 AM', x: 'Still open after 30 min. Staff group reminded.' },
      ] },
    { id: 'c14', guest: 'Musa Garba', ch: 'Telegram', ago: '1 d', unread: false, status: 'done', kind: 'request', category: 'housekeeping', resolvedIn: 22, topic: 'Extra towels, delivered', lang: 'English',
      msgs: [
        { r: 'guest', t: '25 Oct, 7:02 PM', x: 'Please can I get two extra towels in room 206?' },
        { r: 'ai', t: '7:02 PM', x: 'Of course. I have logged this with our housekeeping team and they will update you here.' },
        { r: 'staff', t: '7:24 PM', x: 'Towels delivered to 206, Sir.', by: 'Tunde B.' },
      ] },
  ];

  const staff = [
    { name: 'Amaka Okafor', initials: 'AO', role: 'Front desk, nights', hue: 212 },
    { name: 'Tunde Bello', initials: 'TB', role: 'Front desk, days', hue: 38 },
    { name: 'Chidi Eze', initials: 'CE', role: 'Duty manager', hue: 152 },
  ];

  const FD = { NOW, RATES, STAGES, STAGE_WORD, bookings, byGuest, conversations, staff, nights, total, fmtDay, naira, day };
  window.FD = FD;

  // figures that must agree
  const arriving = bookings.filter((b) => b.in === NOW.date);
  const inHouse = bookings.filter((b) => b.stage >= 2 && b.stage < 4);
  const leaving = bookings.filter((b) => b.out === NOW.date && b.stage < 4);
  console.assert(arriving.length === 3 && inHouse.length === 6 && leaving.length === 4, 'stay counts');
  console.assert(conversations.filter((c) => c.status === 'needs').length === 4, 'four guests need a person');
  console.assert(bookings.every((b) => b.total === b.nights * RATES[b.type]), 'totals come from nights x rate');
})();
