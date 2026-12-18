# Alejo

An AI front desk for Nigerian hotels. It answers guests on Telegram, by phone and in a chat window on the hotel's own website, in Pidgin or English, only from the hotel's own facts. When it does not know, it asks the staff, who answer once from a live dashboard, and the answer is saved for every guest after. The same dashboard runs the desk: bookings, check-in and check-out, payments, earnings and a Telegram message to the staff group for every booking.

Live site: https://alejo-nine.vercel.app (the staff dashboard demo is at `/app`).

## How it fits together

```
Guest on Telegram ──► n8n bot workflow ──► Cohere (answers only from the knowledge base)
Guest on the phone ─► Vapi assistant ────► n8n "Vapi Tools" workflow
Guest on the hotel's website ─► widget.js ─► edge function `web-guest` ─► Cohere
                                  │
                                  ▼
                        Supabase (Postgres + Auth + Realtime + Edge Functions)
                                  ▲
Staff dashboard (website/app) ────┘   live updates, replies, facts, bookings, payments
Marketing site (website)  ───► Supabase edge function `demo-request` ► n8n ► Telegram alert
Every booking, check-in and check-out ─► `staff_alerts` ─► edge function `staff-alerts` ─► the hotel's staff group on Telegram
```

- **Telegram guest journey:** booking, check-in reminder with a one-tap code, questions answered from facts, staff handoff, checkout, thank-you.
- **Hotel website:** one script tag adds the chat window. It answers from the facts, shows a **Book a room** button whenever a visitor asks to book or about a room's price or availability, and can check the site's own booking form against live availability. Website bookings and Flutterwave payments reach the dashboard (`web-guest`, `flutterwave-webhook`). The visitor is told before a chat is saved, and saved chats are deleted after 30 days.
- **Dashboard:** Today, Inbox, Enquiries, Ratings, Bookings, Guests, Calendar, and for the hotel Earnings, Activity, Facts, Settings and Team. It shows sample data until a staff member signs in, then it shows the hotel's real data and updates by itself.
- **Bookings:** walk-in, phone, website and Telegram bookings, several rooms in one booking (each room may have its own dates), discounts, part payments with undo, cancel and delete, early check-in and early check-out. A booking of several rooms is one line in the list, with **Check in all** and **Check out all** for its rooms. A stay can be recorded up to 7 days late, a guest who has already left can be recorded as checked out, and the check-out day of one room or of every room of a booking can be moved.
- **Staff alerts:** every new booking, check-in and check-out, from any source, sends one Telegram message to the hotel's own staff group, using the hotel's own bot. The rooms of one booking arrive as one message.
- **Push notifications:** each staff member can switch them on for their own phone or computer (the dashboard asks at sign-in and switches them on once allowed; the Notifications button changes or stops them) for bookings, guest requests, website chat follow-ups and website payments (sql/062, edge function `push-send`). They are separate from the Telegram staff alerts, and on iPhone the dashboard has to be added to the Home Screen first.
- **Staff app:** an Android app (`mobile/`) opens the dashboard full screen, with tabs along the bottom and the same notifications. Build it with `python -I execution/build_android_app.py`; see `mobile/README.md`.
- **Staying signed in:** staff are signed out when the tab closes, because a front desk computer may be shared. An owner can tick "Keep me signed in" on their own device. In the installed app on a phone or tablet, every member of staff stays signed in until they sign out.
- **Messages to the guest:** a guest already linked to the hotel's bot gets a confirmation the moment a booking is made (`guest_booked`, sql/060). A brand-new walk-in cannot be reached by a bot, so an optional sender (`execution/telegram_sender.py`, sql/061) runs on the hotel's own PC, signed in as a normal Telegram account the hotel chooses, and sends one first message by phone number with the bot's link; the guest taps Start and the bot takes over. It is off unless switched on for a hotel (`hotel_admin.py outreach SLUG on`), sends only slowly, by day, up to a daily cap, never twice to one number, and stops for good when a guest replies STOP. It reaches the database only through the `guest-outreach` function with a shared key.
- **Several hotels:** every table carries a `hotel_id` and row-level security keeps each hotel's data apart. A platform admin can switch between hotels; a hotel's staff see only their own.
- **Hosting:** the site and dashboard are static files on Vercel. Everything else runs in Supabase and n8n. For real use, plan for paid tiers: Vercel's free Hobby plan is for non-commercial use only, and Supabase's free plan has no automatic backups (`execution/backup_db.py` takes a manual one).

## Folders

| Folder | What is in it |
|---|---|
| `website/` | The marketing site (`index.html`, `site.css`, `site.js`), the website chat widget (`widget.js`) and the staff dashboard (`app/`), plain HTML, CSS and JavaScript with no build step |
| `mobile/` | The Android staff app, a thin shell around `website/app` |
| `sql/` | Database schema, policies and functions, run in numbered order (`001` to `062` so far). Every change to stays and money is a database function that checks who is calling |
| `supabase/functions/` | Edge functions: `demo-request`, `staff-reply`, `staff-typing`, `staff-copilot`, `staff-team`, `staff-alerts`, `guest-outreach`, `push-send`, `telegram-proxy`, `web-guest`, `flutterwave-webhook` |
| `execution/` | Scripts: build and update the n8n workflows, run SQL and deploy functions, build and deploy the site, back up the database, add a hotel, end-to-end test helper. The `test_*` files are the tests (see Tests) |
| `knowledge/` | The 70-answer Nigerian hotel knowledge base that gets loaded into the database. Each hotel's own facts are kept local and are not committed |
| `E2E_TEST_CHECKLIST.md` | A step-by-step manual test of the whole product |

## Set up

1. Copy `.env.example` to `.env` and fill in every value. Never commit `.env`.
2. Create a Supabase project and run the SQL files in `sql/` in numbered order. Load the knowledge base with `python execution/load_knowledge.py`.
3. Create the n8n credentials and workflows: `python execution/build_n8n_workflows.py` (flags `--only-demo-alert`, `--only-dashboard-reply`, `--only-typing` rebuild a single workflow).
4. Deploy the edge functions: `python execution/supabase_admin.py deploy <name> supabase/functions/<name>/index.ts` (add `--verify-jwt` for `staff-reply` and `staff-typing`). Placeholders like `__ENV:NAME__` in the sources are filled from `.env` at deploy time.
5. Create your own staff login: `python execution/supabase_admin.py staff-user you@example.com "Your Name" owner`.
6. Deploy the site: `python execution/deploy_vercel.py` (needs the Vercel CLI and `vercel login`).
7. Run through `E2E_TEST_CHECKLIST.md`. `python execution/e2e_helper.py check` runs a quick pre-flight.

To preview locally: `cd website && python -m http.server 8077`, then open http://127.0.0.1:8077.

## Tests

Each database change has a dry-run test that always rolls back, so nothing is applied:

```
python -I -X utf8 execution/dry_run_sql.py sql/059_change_checkout_all.sql execution/test_change_checkout_all.sql
```

It prints `PASS: ALL OK` when every check holds. The pure parts of the edge functions and of the dashboard are plain JavaScript and run in Node, for example `node execution/test_web_guest.js` and `node execution/test_staff_alerts.js`. The sender's tests run with `python execution/test_telegram_sender.py` (needs `pip install telethon`). To change the database for real, run the migration with `supabase_admin.run_sql` after its dry run passes.

## Secrets

The anon key in `website/app/live.js` is public by design, because row-level security decides what a signed-in user can see. Every other key lives in `.env` and in the n8n credential store. The service-role key is never used in the browser.

## Sample content

Prices, the BrightSide Hotel facts, the demo email `demo@alejo.example`, and the sample guests in the demo dashboard are placeholders to replace before a real launch.

## Credits

Lagos photographs are from Wikimedia Commons and The Metropolitan Museum of Art, each with its own licence and author listed in `website/assets/photos/credits.json` and in the site footer; music in any promo video is "Happy Beats / Business Moves" by Sascha Ende (CC BY 4.0).
