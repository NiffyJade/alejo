-- One-row snapshot used by the "Alejo Outreach - Daily Summary" workflow (Slack). Counts only, no personal data.
create or replace view outreach_stats as
select
  (select count(*) from outreach_leads
     where last_sent_at >= (date_trunc('day', now() at time zone 'Africa/Lagos') at time zone 'Africa/Lagos'))  as sent_today,
  (select count(*) from outreach_leads where status = 'sent' and step < 3)   as in_sequence,
  (select count(*) from outreach_leads where status = 'sent' and step >= 3)  as sequence_finished,
  (select count(*) from outreach_leads where status = 'replied')             as replied,
  (select count(*) from outreach_leads where status = 'bounced')             as bounced,
  (select count(*) from outreach_leads where status = 'opted_out')           as opted_out,
  (select count(*) from outreach_due)                                        as due_now,
  (select count(*) from outreach_leads where kind = 'person' and contact_name <> '') as named_leads;

alter view outreach_stats set (security_invoker = true);
revoke all on outreach_stats from anon, authenticated;
