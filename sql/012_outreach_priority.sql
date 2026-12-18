-- Executives campaign (named owners / CEOs / GMs) is emailed ahead of generic team-inbox leads: the Sender orders by prio.
-- prio is appended last because `create or replace view` cannot reorder existing columns.
create or replace view outreach_due as
select l.id, l.place_id, l.contact_name, l.contact_title, l.contact_email, l.contact_linkedin, l.notes,
       l.status, l.step, l.next_send_at, l.gmail_thread_id, l.gmail_message_id, l.unsubscribe_token, l.created_at,
       p.name as hotel_name, p.city, p.website,
       l.campaign,
       case when l.campaign = 'executives' then 0 else 1 end as prio
from outreach_leads l
join outreach_places p using (place_id)
where l.email_status not in ('invalid', 'disposable')
  and not exists (select 1 from outreach_suppressions s where s.email = lower(l.contact_email))
  and (
    (l.kind = 'person' and l.contact_name <> ''
       and coalesce(nullif(l.contact_linkedin, ''), nullif(p.company_linkedin, '')) is not null)
    or (l.campaign <> 'main' and l.kind = 'generic')
  )
  and (
    l.status = 'new'
    or (l.status = 'sent' and l.step < 3 and l.next_send_at <= now())
  );

alter view outreach_due set (security_invoker = true);
revoke all on outreach_due from anon, authenticated;
