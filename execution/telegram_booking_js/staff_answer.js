// "Format staff answer" (Telegram bot, staff group): turns what came back (the on-demand report, the assistant's answer, an error or a plain
// help request) into one tidy Telegram message. Text is HTML-escaped first; only the headings are made bold, so nothing a guest wrote can
// become markup. Headings are: the first line of a report, lines in CAPITALS, and lines that end with a colon.
const j = $input.first().json || {};
const c = ($('Classify').first().json) || {};
const esc = (t) => String(t).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const HELP = ['Ask me about the hotel, right here in the group:',
  '• /report · today\'s report: arrivals, leaving, rooms free, money and what needs you',
  '• /ask who is booked in today?',
  '• @' + String(((c.hotel || {}).bot_username) || 'this_bot').replace(/^@/, '') + ' how many rooms are free?',
  '• or start a message with "Alejo", for example "Alejo, who is in house?"',
  'I read the hotel\'s live records, so answers are current. Replies to a guest alert still go to that guest.'].join('\n');
let raw, report = false;
if (typeof j.text === 'string' && j.chat_id) { raw = j.text; report = true; }                 // the on-demand report (Compose daily summary)
else if (typeof j.answer === 'string' && j.answer.trim()) raw = j.answer.trim();
else if (c.kind === 'help' || (j.type === 'staff_question' && j.kind === 'help')) raw = HELP;
else raw = 'Sorry, I could not get that just now. Please try again in a minute.';
const lines = raw.split('\n').map((l) => l.replace(/\s+$/, ''));
const html = lines.map((l, i) => {
  const t = l.trim();
  if (!t) return '';
  const head = (report && i === 0) || /:$/.test(t) || (/[A-Z]{3}/.test(t) && t === t.toUpperCase() && !/[a-z]/.test(t));
  return head ? '<b>' + esc(t) + '</b>' : esc(l);
}).join('\n').replace(/\n{3,}/g, '\n\n').slice(0, 3800);
return [{ json: { text: html, reply_to: c.message_id || null } }];
