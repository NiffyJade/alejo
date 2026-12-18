-- Cold-outreach sending: unsubscribe tokens, a suppression list and the "who is due an email now" view.
-- Used only by the n8n "Alejo Outreach - Sender / Replies / Unsubscribe" workflows (service role). RLS on, no policies.

alter table outreach_leads add column if not exists gmail_message_id  text not null default '';
alter table outreach_leads add column if not exists unsubscribe_token uuid not null default gen_random_uuid();
create unique index if not exists outreach_leads_unsub_idx on outreach_leads (unsubscribe_token);

-- Anyone who unsubscribes or whose address bounces. Never emailed again, even if a re-scrape finds them.
create table if not exists outreach_suppressions (
  email      text primary key,                -- lower-case
  reason     text not null default '',        -- opted_out | bounced | replied_stop
  created_at timestamptz not null default now()
);
alter table outreach_suppressions enable row level security;

-- Leads that should get an email right now:
--   * step 0: a new lead with a named person, a usable email and a LinkedIn link
--   * step 1-2: a follow-up whose wait has passed
-- Follow-ups sort first so an in-flight sequence is never starved by new leads.
create or replace view outreach_due as
select l.id, l.place_id, l.contact_name, l.contact_title, l.contact_email, l.contact_linkedin, l.notes,
       l.status, l.step, l.next_send_at, l.gmail_thread_id, l.gmail_message_id, l.unsubscribe_token, l.created_at,
       p.name as hotel_name, p.city, p.website
from outreach_leads l
join outreach_places p using (place_id)
where l.kind = 'person'
  and l.contact_name <> ''
  and l.email_status not in ('invalid', 'disposable')
  and not exists (select 1 from outreach_suppressions s where s.email = lower(l.contact_email))
  and (
    (l.status = 'new' and coalesce(nullif(l.contact_linkedin, ''), nullif(p.company_linkedin, '')) is not null)
    or (l.status = 'sent' and l.step < 3 and l.next_send_at <= now())
  );

alter view outreach_due set (security_invoker = true);
revoke all on outreach_suppressions, outreach_due from anon, authenticated;
