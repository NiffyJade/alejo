// "Compose alert" (Error Alert workflow): turn n8n's failure report into a Slack message. Secrets and phone numbers or chat ids
// are blanked out, and the same step failing again within 5 minutes is counted instead of posted, so an outage cannot flood Slack.
const CHANNEL_ID = '__CHANNEL__';
const e = $input.first().json || {};
const ex = e.execution || {}, wf = e.workflow || {}, err = ex.error || (e.trigger || {}).error || {};
const clean = s => String(s || '')
  .replace(/telegram-proxy\/[^\s"'\\]+/g, 'telegram-proxy/[hidden]')
  .replace(/\d{6,12}:[A-Za-z0-9_-]{30,}/g, '[bot token]')
  .replace(/\+?\b\d{9,15}\b/g, '[number]')
  .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const step = ex.lastNodeExecuted || (err.node && err.node.name) || 'unknown step';
const key = (wf.name || '?') + ' | ' + step;
const store = $getWorkflowStaticData('global');
store.sent = store.sent || {};
const now = Date.now(), prev = store.sent[key] || { at: 0, held: 0 };
if (now - prev.at < 5 * 60000) { store.sent[key] = { at: prev.at, held: prev.held + 1 }; return []; }
store.sent[key] = { at: now, held: 0 };
const lines = [`:rotating_light: *Workflow failed:* ${clean(wf.name || 'unknown workflow')}`, `Step: ${clean(step)}`,
  `Error: ${clean(err.message || 'unknown error').slice(0, 400)}`];
if (prev.held) lines.push(`The same step failed ${prev.held} more time${prev.held === 1 ? '' : 's'} since the last alert.`);
if (ex.url) lines.push(ex.url);
return [{ json: { channel: CHANNEL_ID, text: lines.join('\n') } }];
