# Cold outreach to Nigerian hotels (Alejo)

Find hotel owners / MDs / GMs in Nigeria, email each one a short 3-email sequence about Alejo, and stop when they reply, bounce or unsubscribe. Leads live in Supabase; everything runs in n8n; the scripts in `execution/` build, trigger and inspect it.

Target: 1,000 leads, each with a named person, a deliverable email and a LinkedIn link. State on 2026-11-06: **7 named leads**, sourcing blocked on credits (see Limits), Sender built and tested but switched off.

## Who we pitch
Independent hotels, guest houses and serviced apartments (roughly 10 to 150 rooms). Owner, founder, chairman, CEO, MD first, then General Manager. Not chains (Radisson, Marriott, Hilton, Mövenpick, Federal Palace, Transcorp and so on): they buy centrally. A hotel's inbox (info@, reservations@) is acceptable as the address, as long as the email is addressed to the named person and says where the address came from.

## Pieces
| Piece | Where | Notes |
|---|---|---|
| Tables | `sql/007_outreach_leads.sql`, `sql/008_outreach_sending.sql` | `outreach_places`, `outreach_leads`, `outreach_suppressions`, views `outreach_ready`, `outreach_due`. RLS on, no policies: service role only. |
| Builder | `execution/build_outreach_workflows.py` | Creates or updates the n8n workflows by name. `--only sourcing\|people\|sender\|unsubscribe\|replies`, `--activate`. |
| Runner | `execution/outreach_run.py` | `people`, `source`, `send`, `status`, `report`, `export`. |
| n8n: People to Leads | id `fBFaO8chpvgFrXRs` | Firecrawl LinkedIn search, then hotel domain, then best inbox, saved to Supabase. The main lead source. |
| n8n: Lead Sourcing | id `fK1Stll0mgHhG5mi` | Apify Google Maps scraper. Company-level only (hotel inboxes, company LinkedIn page). |
| n8n: Sender | id `GvjbzqWgpwWuSH3S` | Inactive until switched on. Schedule `*/20 8-15 * * 1-5` Lagos time. |
| n8n: Replies | id `WQCJtsfnr2Ir3M8m` | Inactive. Gmail Trigger every 5 minutes. |
| n8n: Unsubscribe | id `pZO1IKzJhs0bEAaz` | Active. Needs no Gmail. |
| n8n: Notify | id `py3mCoB0rPnt8vHm` | Sub-workflow, the only place that knows the Slack channel. Every other workflow calls it. Must stay published (active). |
| n8n: Error Alert | id `RD5Q3r3Y5HL8fBJa` | Every outreach workflow's `errorWorkflow` points here; a failure posts to Slack. |
| n8n: Reminders | id `uiuobA3V6aXzd6dC` | Every morning 08:30 Lagos it posts to Slack any reminder whose date is today. Add one by appending to `REMINDERS` in `execution/build_outreach_workflows.py` and running `--only reminders --activate`. First one: Durem Lodge demo chase on 2026-12-01. |
| n8n: Daily Summary | id `6o21nh6sqVTs6H43` | Weekdays 16:30 Lagos, also on demand (`outreach_run.py summary`). Reads the `outreach_stats` view (`sql/009_outreach_stats.sql`). |

`.env` names (values never printed or committed): `FIRECRAWL_API_KEY`, `APIFY_API_TOKEN`, `OUTREACH_PEOPLE_PATH`, `OUTREACH_SOURCING_PATH`, `OUTREACH_SEND_PATH`, `OUTREACH_UNSUB_PATH`, plus the existing `N8N_*` and `SUPABASE_*`. The webhook paths are the secret: do not log them.

## Procedure

### 1. Source leads (spends Firecrawl credits)
```
python execution/outreach_run.py people --cities "Lagos,Abuja" --kinds "hotel,guest house" --limit 20 --max-searches 6 --max-companies 60 --max-credits 30
```
Check the balance first (`GET https://api.firecrawl.dev/v2/team/credit-usage`). `--max-credits` is checked before any call and aborts a run whose worst case is over the cap. A search costs about 0.2 credit per profile. The paid site search is off by default (`site_search`); n8n guesses the domain for free instead. Measured yield: 120 profiles gave 52 independent hotels, 9 domains found, 7 ready leads (about 3.4 credits per ready lead).

Apify (`source`) only adds company-level rows and is capped by the account's plan (see Limits). Its decision-maker add-on returned almost nothing for Nigeria: do not use `--leads-per-place` above 0 without a reason.

### 1b. Import a Google Maps sheet (the Oyo State batch)
The Google Sheet "Oyo State Lead Gen" (id in `SHEET_OYO` in `execution/outreach_run.py`) holds Google Maps businesses: name, category, phone, website, address, town. No emails, no people, no LinkedIn. Import it with:
```
python execution/outreach_run.py import-sheet            # reads the sheet via n8n, scrapes each hotel site for an email, saves leads as 'queued'
python execution/outreach_run.py release --campaign oyo  # lets the Sender email them (queued -> new)
```
What the import keeps: independent lodging only (hotel, guest house, resort, apartments, lodge), no chains, a website of its own (not Facebook/booking/blog pages), an email found on the site, a working mail server (MX) for its domain, no duplicate address. First run: 473 rows, 220 independent lodging, 45 own websites, 30 with an email, 27 imported (one rejected by hand: it looked like a private Gmail). 87 more have a phone number only: they cannot be emailed.

These leads carry `campaign = 'oyo'` and no person's name, so the Sender greets "Hello <Hotel> team," and asks the inbox to pass it to the owner or whoever handles guest messages. They do **not** need a LinkedIn link. The `outreach_due` view (`sql/010`, widened by `sql/011`) lets generic (no-name) leads through only when their campaign is not `main`; unreviewed Google Maps rows default to `main`, so they can never be emailed by accident. Always review the printed list before `release` and reject odd ones (`update outreach_leads set status='rejected' where contact_email='...'`).

### 1c. Hotel inboxes from Apify Google Maps scrapes (campaign 'december', the IJGB angle)
```
python execution/outreach_run.py source --city "Lekki, Lagos" --per-query 30 --leads-per-place 0 --max-usd 0.9 --queries "hotel,guest house,serviced apartments"
python execution/outreach_run.py adopt --campaign december     # review + queue (nothing is sent)
python execution/outreach_run.py release --campaign december   # let the Sender email them
```
`source` saves places and every email found on their websites as generic rows in campaign `main` (never emailed). `adopt` then reviews them: drops chains, non-lodging, social/booking sites, broken names, junk, emails whose domain has nothing to do with the hotel, addresses or hotel groups already in the pipeline, and domains with no mail server; keeps ONE best inbox per hotel (reservations > info > others); marks everything else `rejected` with the reason. Cost on the Apify FREE plan is about $0.008 per hotel (account cap $5 a month); each `source` run also carries its own `--max-usd` hard cap. Pick areas the first scrape did not cover (a city name alone returns the same top hotels).

**December copy (version 2):** campaign `december` uses the December / IJGB wording (channel-neutral on purpose: no Telegram, no WhatsApp promise, because WhatsApp is not live). The older campaigns (`main`, `oyo`) keep version 1 so hotels mid-sequence get consistent emails. Both versions live in the Sender's Compose node (`COMPOSE_JS`).

### 2. Review before anything is sent
`python execution/outreach_run.py export` writes `.tmp/outreach_leads.csv` (personal data: keep it in `.tmp/`, never commit). Look for wrong-hotel domain guesses and odd addresses. To drop a lead: `update outreach_leads set status='rejected' where contact_email='...'` (via `execution/supabase_admin.py query`).

### 3. Preview and test
- Preview without Gmail: not possible once the Sender needs activating, so use `send --mode test`.
- `python execution/outreach_run.py send --mode test --per-run 3 --test-to <your own address>` really sends through Gmail, but every email goes to `--test-to`, and no lead is advanced. The webhook can never run a real send.
- The follow-up "Gmail reply in same thread" step was tested on 2026-11-06 with a plus-alias recipient: it stays in the original thread and addresses the original recipient, **but n8n also adds our own address to To**. So every follow-up leaves a copy in our inbox with the SENT label; the Replies Classify node ignores anything with a SENT label (kind `self`). Keep that rule, otherwise our own follow-up counts as a hotel reply and stops the sequence.
- Gmail "simple" output (what the Replies trigger gives) has `From` and `To` as "Name <addr>" strings plus `Subject`, `snippet`, `threadId` and `labels`; `labelIds` appears only on send/reply results. The Gmail Trigger node itself is still untested live (it has no credential until the user attaches one).

### 4. Go live (the user does these, in n8n)
1. Attach the Gmail credential to the Sender and Replies Gmail nodes.
2. In the Sender's Config node set `SENDER_NAME`, a real postal `ADDRESS`, and `LIVE = true`. The node throws if either still says TODO.
3. Activate Sender and Replies. Warm up at 15 to 20 emails a day (`DAILY_CAP`), then raise to 30. Never above 40 a day from one mailbox.

Sequence (plain text, step 0/1/2): day 0, day 3, day 8, follow-ups in the same Gmail thread. Each email carries the sender name, postal address and an unsubscribe link. Copy lives in the Sender's Compose node (`COMPOSE_JS` in the builder): change it there and keep it free of claims we cannot back up (no prices, no customers, no WhatsApp: WhatsApp is not live and the phone assistant has no number).

### 5. After sending
- `status send`, `report`, `export` show progress.
- Replies, bounces and opt-outs flip the lead's status, add bounces/opt-outs to `outreach_suppressions` (never emailed again) and send a Telegram alert to the staff group for replies and opt-outs.
- Reply to interested hotels yourself from the Gmail inbox.

### 1d. Executives campaign (owners, CEOs, MDs, GMs, hotel managers; campaign `executives`)
Named people with a LinkedIn link, emailed by name, with their own copy (version 3 in the Sender's Compose node: revenue and control angle, channel-neutral, role-aware: "As the CEO of X, you...").
```
python execution/outreach_run.py people --campaign executives --max-searches 24 --limit 20 --max-credits 100 --max-companies 120 --queries "q1|q2|..."
python execution/outreach_run.py review  --campaign executives   # rejects inboxes/hotels already used by another campaign, lists the rest
python execution/outreach_run.py release --campaign executives   # queued -> new
```
- `--campaign` other than `main` saves leads as `queued`, so nothing is emailed straight from sourcing.
- The Sender orders by `prio` (view `outreach_due`, sql/012): executives are emailed before the team-inbox campaigns; follow-ups still come first. Executives have their OWN daily allowance, `EXEC_CAP = 15` in the Plan batch node (not counted in `DAILY_CAP` 30 in Config), so the total can reach 45/day.
- Pilot 17 Nov 2026 (24 searches, 12 cities, 2 title groups): 189 profiles, 60 independent hotels, 11 websites found, 6 leads, 40 credits. `review` dropped 1 (Owu Crown, already replied in `oyo`). The bottleneck is the free domain guess (about 18 percent of hotels). `site_search` costs 2 credits per hotel and would find more sites.
- Paid website lookup (`people ... --site-search`, 2 credits per hotel): the same 24 searches went from 11 to 14 websites and 6 to 8 leads for 52 extra credits. Not worth repeating on the same hotels.
- Email databases (Enrow by name+company, Hunter by name+domain) found 0 of 11 owners/GMs and charged nothing: small Nigerian hotels are not covered. Do not retry. Private Gmail/Yahoo addresses are not sourced; only addresses a hotel publishes itself are used.
- A LinkedIn "person" whose name is really the hotel (e.g. "Carlson Hotel") must be rejected before release (check `review` output).
- LinkedIn route: `.tmp/executives_linkedin.csv` (name, title, hotel, profile link, 300-char connection note, follow-up message), sent by hand from the user's own LinkedIn. Personal data: keep in `.tmp/`.
- The n8n credential "Alejo Outreach - Firecrawl key" holds the key. When the key changes, update `.env` and PATCH that credential (`PATCH /api/v1/credentials/<id>` with `{"data": {"name": "Authorization", "value": "Bearer <key>"}}` works).

## Slack notifications
Channel: `#alejo-outreach` (the bot must be invited: `/invite @<bot>`). Setup, once the channel exists and the bot is in it: `python execution/outreach_run.py slack-setup` (finds the channel, saves `SLACK_OUTREACH_CHANNEL_ID` to `.env`, refreshes Notify and posts a first summary). Until then every Slack call is a silent no-op, so nothing else depends on it.

What gets posted: emails sent (one post per Sender run: hotel, person, which email of 3, sent today against the cap; `TEST send` for test mode; nothing for dry runs), replies, bounces and opt-outs (also still alerts the Telegram staff group), unsubscribes, lead-sourcing results (profiles, hotels, websites, ready leads, Firecrawl credits used and left, and a warning under 50), a weekday 16:30 summary, and any workflow failure (name, step, error, link).

To change a message, edit the `notify(...)` text in the builder. To change the channel, change `SLACK_OUTREACH_CHANNEL_ID` and run `build_outreach_workflows.py --only none` (refreshes Notify only). Slack posts are fire-and-forget (`waitForSubWorkflow` off, `onError` continue): a Slack outage must never stop sending or reply handling. The Slack node adds an "automated with n8n" footer unless `includeLinkToWorkflow` is false (it is).

## Rules that have bitten us
- **Do not rebuild the Sender or Replies with the builder after the user has edited them in n8n**: it overwrites their Config values and Gmail credentials. To roll new builder changes into them use `python execution/build_outreach_workflows.py --merge sender` (or `replies`): it adds the new nodes and connections, refreshes only the Replies Classify/Decide code, and keeps credentials and Config. For anything else, GET the workflow, edit the node, PUT back with only `executionOrder`, `timezone`, `saveDataSuccessExecution`, `saveExecutionProgress` (and `errorWorkflow`) in `settings`.
- **Replies: never read `$('Classify').item` before checking the lead lookup found something.** For an email that is not one of our threads the lookup returns an empty item with no pairing info, `.item` throws "Multiple matches", the run fails and any real reply later in the same poll batch is skipped. This failed 53 runs (and sent 53 false failure alerts to Slack) between 2026-11-06 and 2026-11-16; fixed 2026-11-16 (Decide now checks the lead first). Audit used to prove nothing was missed: read each lead's Gmail thread and compare with the database (our own messages are recognisable by template text; a thread read returns no From header or labels).
- n8n only lets a workflow call a sub-workflow that is **published**, so Notify must be activated before any workflow referencing it is saved (the builder does this).
- n8n refuses to activate a workflow whose Gmail nodes have no credential.
- The n8n host (`niffyjade-n8n-free.hf.space`) has **no Apify community node**: call Apify over REST with the header credential. It reaches Firecrawl and hotel sites, but **not DuckDuckGo** (times out) and some Telegram hosts.
- The n8n Code sandbox has no `URL` object: parse URLs by hand. `this.helpers.httpRequest` works there.
- Firecrawl search returns 429 unless requests are spaced (batching 1 per 2.5 s plus retries).
- Domain guessing is verified by every distinctive name word plus a Nigeria marker (Nigeria, +234, naira, ₦) on the page. Without that it picks other countries' hotels.
- Test node code offline first (`.tmp/harness*.js`, `.tmp/unit_replies.js`, `.tmp/sender_flow_test.py`). Do not set `globalThis.URL = undefined` in a harness: it breaks Node's `fetch`.
- Heredocs halve backslashes: write regexes and JS with the Edit/Write tools.
- Scraper artifacts: digit-prefixed addresses like `2433info@` are cleaned; role inboxes (support@, hr@, spa@) score lower than reservations@ and info@.

## Limits and costs (check before spending)
- **Firecrawl:** plan has 1,000 credits a month, resets 30 Nov. Balance fell 213, then 83, then 16 with no run of ours after 2026-11-03: something else uses the key. Check the dashboard and rotate the key before any more sourcing.
- **Apify:** FREE plan, hard cap $5 a month (about $3.7 used). Places cost about $0.008 each; the leads add-on is $0.10 per lead on FREE.
- **Apollo:** free plan blocks the API for both people search and enrichment (people/match returns API_INACCESSIBLE, tested 30 Nov 2026). 200 credits usable only by hand in the Apollo web app or Chrome extension.
- 1,000 named leads at today's hit rate (about 13 percent of hotels) needs roughly 3,500+ Firecrawl credits. Raising the domain-guess rate from 17 percent is the cheapest lever (more slug patterns, cross-match against `outreach_places`).

## Compliance
Commercial email needs the sender's identity, a postal address and a working opt-out (all in the footer; the unsubscribe link is live). Honour opt-outs at once. Mention the source of the address (done by the "I found this address on your website" line). Under Nigeria's NDPA, keep to business contacts, minimal data and a clear opt-out.

## Housekeeping
The Firecrawl key and the Apify token were pasted into chat: revoke or rotate both when the campaign ends. Remove `.tmp/outreach_leads.csv` when finished with it.
