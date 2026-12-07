// "Compose payment reminder" (Scheduler, part L): website bank transfers and online payments with no payment recorded (sql/042).
// The input is what bank_transfer_due returned. They are marked as reminded only after Telegram took the message. Plain text.
const due = (($input.first() || {}).json || {}).due || [];
if (!due.length) return [];
const day = d => new Intl.DateTimeFormat('en-GB', { weekday: 'short', day: 'numeric', month: 'short', timeZone: 'UTC' }).format(new Date(d + 'T00:00:00Z'));
const ago = h => h < 48 ? `${h} hour${h === 1 ? '' : 's'}` : `${Math.floor(h / 24)} days`;
const online = r => r.pay === 'flutterwave';
const block = r => [
  `• ${r.name || 'A guest'}${r.phone ? ', ' + r.phone : ''}`,
  `${r.rooms}, ${day(r.check_in)} to ${day(r.check_out)}${Number(r.amount) ? ', N' + Number(r.amount).toLocaleString('en-US') : ''}`,
  `Booked ${ago(r.hours)} ago, website ref ${r.reference}`,
  online(r) ? 'Online payment (Flutterwave), not checked' : r.proof ? `Bank transfer. Receipt: ${r.proof}` : 'Bank transfer. Receipt: in the hotel email',
  r.number >= 3 ? '🚨 This is the last reminder. Please tell the manager.' : '',
].filter(Boolean).join('\n');
const checks = [
  due.some(r => !online(r)) ? `Bank transfer: check the hotel's bank account, not only the receipt.` : '',
  due.some(online) ? 'Online payment: find the website ref in Flutterwave. It must say successful, for the full amount.' : '',
].filter(Boolean).join('\n');
return [{ json: { refs: due.map(r => r.reference),
  text: `💰 Website payment not yet recorded\n\n${due.map(block).join('\n\n')}\n\n${checks}\n` +
    `Money is there: open the booking in Alejo and tap Record payment.\n` +
    `Not there: call the guest. A manager can cancel the booking to free the room.` } }];
