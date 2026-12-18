-- Cold-outreach pipeline: hotels found on Google Maps and the decision-makers to email.
-- Written and read only by the n8n "Alejo Outreach - ..." workflows (service role); RLS is on with no
-- policies, so the public anon key and signed-in hotel staff can read and write nothing here.

create table if not exists outreach_places (
  place_id      text primary key,               -- Google Maps place id
  name          text not null default '',
  city          text not null default '',
  address       text not null default '',
  website       text not null default '',
  phone         text not null default '',
  company_linkedin text not null default '',    -- the hotel's own LinkedIn page, if the website links to one
  generic_emails text[] not null default '{}',  -- info@ / reservations@ style addresses found on the website
  raw           jsonb not null default '{}',    -- the full scraper row, so we can re-read it without paying again
  created_at    timestamptz not null default now()
);

create table if not exists outreach_leads (
  id            uuid primary key default gen_random_uuid(),
  place_id      text not null references outreach_places (place_id) on delete cascade,
  kind          text not null default 'person' check (kind in ('person','generic')),
  contact_name  text not null default '',
  contact_title text not null default '',
  contact_email text not null,
  email_status  text not null default 'unknown',  -- ok | invalid | disposable | catch_all | unknown (from the scraper's verifier)
  contact_linkedin text not null default '',      -- the person's own profile
  department    text not null default '',
  -- sending state
  status        text not null default 'new'
                check (status in ('new','queued','sent','replied','bounced','opted_out','rejected')),
  step          int  not null default 0,          -- how many emails in the sequence have gone out
  last_sent_at  timestamptz,
  next_send_at  timestamptz,
  gmail_thread_id text not null default '',
  notes         text not null default '',
  created_at    timestamptz not null default now(),
  unique (place_id, contact_email)
);
create index if not exists outreach_leads_status_idx on outreach_leads (status, next_send_at);
create index if not exists outreach_leads_email_idx on outreach_leads (lower(contact_email));

alter table outreach_places enable row level security;
alter table outreach_leads  enable row level security;

-- A lead is "ready" when it has a deliverable-looking email AND a LinkedIn link (the person's, else the hotel's).
create or replace view outreach_ready as
select l.*, p.name as hotel_name, p.city, p.website, p.company_linkedin,
       coalesce(nullif(l.contact_linkedin, ''), nullif(p.company_linkedin, '')) as linkedin
from outreach_leads l
join outreach_places p using (place_id)
where l.status = 'new'
  and l.email_status not in ('invalid','disposable')
  and coalesce(nullif(l.contact_linkedin, ''), nullif(p.company_linkedin, '')) is not null;

-- The view must not be readable through the public API.
alter view outreach_ready set (security_invoker = true);
revoke all on outreach_places, outreach_leads, outreach_ready from anon, authenticated;
