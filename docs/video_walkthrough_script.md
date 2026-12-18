# Video walkthrough: Hotel Guest Journey, Telegram Bot

Speaking notes, target 13 minutes. Say it in your own words; do not read it out.

## Before you press record

**Do not show these on screen**
- Any Telegram send node's URL field (it contains the relay secret).
- The "Telegram webhook" node (private webhook path).
- Execution input/output of "Update" and "Find hotel" (they contain the Telegram secret header).
- `.env`, the n8n credential editor, real guest names or phone numbers, other hotels' data.
- The rest of Slack `#alejo-outreach`: it also holds outreach messages with real hotel contacts. Crop to the failure alert.

**Set up**
- Use the BrightSide test hotel. Name every test guest "Test <name>".
- Tabs ready: n8n canvas, a clean test execution, Telegram guest chat, Telegram staff group, VS Code on `execution/telegram_booking_js/`, a terminal.
- Run `python execution/e2e_helper.py check`.
- Run the whole demo once off camera.
- Leave a few seconds between messages: the Cohere key is a trial key and rate limits.
- After recording: `python execution/e2e_helper.py cleanup`.

---

## 1. Overview (0:00 to 1:30)

- **Problem:** hotel guests message at all hours. Slow replies lose bookings, and an AI that guesses prices or availability is worse than no reply.
- **Use case:** a front desk on Telegram for Nigerian hotels. It answers questions in English or Pidgin, checks rooms, books, handles check-in and checkout, and hands over to staff when it does not know.
- **Trigger:** one webhook. Telegram posts every guest message, button tap and staff reply to it.
- **Outcome:** the guest gets an answer or a confirmed booking; staff get an alert only when a person is needed; everything is stored in Supabase.
- **Around it:** a scheduler (reminders, thank-you), a phone assistant workflow, a typing indicator helper and a staff dashboard.

## 2. Walkthrough (1:30 to 6:00)

Follow one guest message left to right. Do not try to cover all 89 nodes.

**Entry**
- `Telegram webhook` replies to Telegram immediately, then processes.
- `Update` → `Find hotel` → `Hotel known?`: each hotel's bot sends its own secret header. The database turns it into a hotel. Unknown secret: ignored. One workflow serves many hotels.
- `Attach hotel` → `Classify`: code that labels the update (start link, button tap, staff reply, guest message, shared contact, booking button, menu, rating).
- `Route`: a Switch with one branch per type. Menu buttons skip the AI completely.

**Main path: guest message**
1. `Load context`: one database function returns guest, draft, knowledge, settings, rooms and history.
2. `Build prompt` → `Ask Cohere`: the model returns JSON: intent, dates, room type, name, phone, whether staff are needed.
3. `Parse AI`: validates that JSON and applies safety rules.
4. `Plan booking`: merges new details into the draft and validates dates.
5. `Availability RPC` → `Compose reply`: availability and prices come only from the database.
6. `Needs staff?`: alert the staff group and save an escalation, or reply directly.
7. `Reply style`: plain text, Confirm/Cancel buttons, or "share my phone number".
8. `Save draft`, `Log messages`: logging happens after the reply, so the guest does not wait for it.

**Confirm button:** `Load draft` → `Check confirm` → `Booking action` → `Book room` → `Booking result`. `Book room` calls `telegram_confirm_booking`, so one tap means one booking.

**Failure path:** `Load context` error output → `Context error` → `Send trouble reply` → `Fail: context not loaded` → the separate `Error Alert` workflow → Slack.

**Staff reply:** staff reply to the alert message; the bot finds the open escalation, forwards the answer to the guest, and with `#kb` saves it to the knowledge base.

**Connections:** Telegram (through a Supabase Edge Function relay), Cohere over HTTP, Supabase REST and database functions.

## 3. Technical decisions (6:00 to 8:30)

- **The AI reads, code decides.** The model only extracts intent and details. It never states availability or price, and nothing is booked without a button tap.
- **Alternative considered:** an AI Agent node with tools. Fewer nodes, but harder to test and it could promise a room that is not free.
- **Booking inside a database function** (`telegram_confirm_booking`, which calls `telegram_book_room`): a lock per room type, availability rechecked, guest and booking written in one transaction. Two guests cannot both take the last room.
- **Workflows generated from Python** (`build_n8n_workflows.py`): the JavaScript lives in separate files with unit tests, and changes are versioned in git. An audit refuses to publish if any database call is missing its hotel.
- **Speed:** replies went from about 18.7s to about 4.1s by loading context in one call and no longer saving execution progress after each node.
- **Typing indicator:** a sub-workflow started without waiting, because Telegram's indicator lasts only 5 seconds.
- **Relay:** the n8n host cannot reach api.telegram.org, so outbound calls go through an Edge Function.
- **n8n features to name:** Switch with named outputs, expressions referencing earlier nodes, `alwaysOutputData`, `executeOnce`, continue-on-error, error outputs, Stop and Error, an Error Trigger workflow, workflow static data, Execute Workflow without waiting.

Show `Plan booking` code and one expression here.

## 4. Error handling and edge cases (8:30 to 10:30)

| Problem | What happens |
|---|---|
| Guest data cannot be loaded | Guest gets an apology; the run is failed on purpose; Slack alert |
| Any other step fails the run | Slack alert with workflow, step, error and run link; secrets and numbers blanked |
| Same step keeps failing | Counted for 5 minutes instead of flooding Slack |
| Two Confirm taps at once | One booking; the second is told it was already handled |
| Cohere errors or returns bad JSON | Workflow continues; `Parse AI` falls back to a holding reply and alerts staff |
| Availability lookup returns nothing | Guest is told it cannot be checked; staff alerted |
| Booking fails to save | Guest told not to rely on it; staff alerted with the chat |
| Past date, checkout before check-in, over 30 nights | Caught in code; long stays go to staff |
| Missing details | Draft kept for 6 hours; bot asks only for what is missing |
| Old Confirm button | "Expired" or "details have changed"; nothing booked |
| Guest asks "any update?" | Existing item is nudged, no duplicate; staff alerts at most every 5 minutes |
| Someone types another person's phone number | Not linked; only Telegram's share-contact button links |
| Prompt injection | Prompt treats the message as data; the model has no power to book |
| Danger words (fire, robbery) | Code marks it an emergency whatever the model says |

**Tell the story: two problems I found and fixed**
1. *Double booking.* The bot read the draft in one step and booked in the next, so two simultaneous taps both booked. I reproduced it: two bookings from one request, in 2 of 2 rounds. Fix: `telegram_confirm_booking` locks the draft row until the booking is committed. After: 1 booking in 5 of 5 rounds. Show `sql/039_confirm_once.sql`.
2. *Silent failure.* If loading data failed, the guest heard nothing and nobody was told. Fix: an error output with an apology, plus an Error Trigger workflow. It posts to Slack because Slack still works when the database does not.

**Say the limits too**
- If the database is completely down, the first lookup (`Find hotel`) fails, so the guest gets no reply. I do get the Slack alert.
- The error alert covers the guest bot only, not yet the scheduler or phone workflows.
- Two failures at the very same instant can both post; the 5-minute throttle is best effort.
- If n8n itself is down, nothing alerts. That needs an outside uptime monitor.
- Trial AI key and free n8n hosting: fine for a pilot, not for production.

## 5. Testing (10:30 to 13:00)

**Live test (happy path)**
1. "Do you have a room this Friday to Sunday?" Expect a list from live data.
2. "Deluxe please. My name is Test Ada, my number is 08000000000." Expect a summary with Confirm.
3. Tap Confirm. Expect a reference and a staff alert.
4. Open the execution and show the data at `Parse AI`, `Plan booking` and `Book room`.

**Edge cases**
1. "I want a room from yesterday for two nights." Expect the past-date reply. Show `Plan booking` output.
2. "Do you have a helipad?" Expect a staff alert. Reply `#kb No helipad, but parking is free.` Ask again: it now answers by itself.
3. Tap the old Confirm button again. Expect "expired", no second booking.

**Failed scenario**
Do not break the live bot on camera. Show the Slack alert and the failed runs from the test on 5 December (they say `Send booking result`, because the test used a made-up chat that Telegram refuses). Then show the double-tap test, before and after:

    python -I -X utf8 execution/test_confirm_race_live.py telegram_book_room 1
    python -I -X utf8 execution/test_confirm_race_live.py telegram_confirm_booking 3

The first should print FAIL (the old behaviour), the second PASS. Both write to the BrightSide test hotel and clean up after themselves.

**Unit tests**

    node execution/telegram_booking_js/test.js
    node execution/telegram_booking_js/test_menu.js
    node execution/telegram_booking_js/test_error_alert.js
    python -I execution/check_workflows.py

Never run `build_n8n_workflows.py` during the recording: it publishes to the live workflows.

**Close (15 seconds):** the model handles language, code and the database handle decisions, people handle what neither should guess.
