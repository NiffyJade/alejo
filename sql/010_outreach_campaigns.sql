-- Campaigns: leads imported from a Google Maps sheet (Oyo State) have no person's name and no LinkedIn link.
-- They are emailed as "Hello <Hotel> team," and only when marked campaign = 'oyo'. Lagos/LinkedIn leads (campaign 'main') keep the old rules,
-- so the 36 Google Maps inboxes already in the table are NOT emailed by accident.

alter table outreach_leads add column if not exists campaign text not null default 'main';
create index if not exists outreach_leads_campaign_idx on outreach_leads (campaign, status);

create or replace view outreach_due as
select l.id, l.place_id, l.contact_name, l.contact_title, l.contact_email, l.contact_linkedin, l.notes,
       l.status, l.step, l.next_send_at, l.gmail_thread_id, l.gmail_message_id, l.unsubscribe_token, l.created_at,
       p.name as hotel_name, p.city, p.website,
       l.campaign                                   -- new columns can only be added at the END of an existing view
from outreach_leads l
join outreach_places p using (place_id)
where l.email_status not in ('invalid', 'disposable')
  and not exists (select 1 from outreach_suppressions s where s.email = lower(l.contact_email))
  and (
    -- named person with a LinkedIn link (the original rule)
    (l.kind = 'person' and l.contact_name <> ''
       and coalesce(nullif(l.contact_linkedin, ''), nullif(p.company_linkedin, '')) is not null)
    -- sheet-imported hotel inbox, addressed to the team
    or (l.campaign = 'oyo' and l.kind = 'generic')
  )
  and (
    l.status = 'new'
    or (l.status = 'sent' and l.step < 3 and l.next_send_at <= now())
  );

alter view outreach_due set (security_invoker = true);
revoke all on outreach_due from anon, authenticated;
