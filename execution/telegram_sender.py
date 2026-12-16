"""Sends the first Telegram message to a brand-new walk-in (sql/061_guest_outreach.sql), from a normal Telegram account, on the hotel's own PC.

A bot cannot message someone who has never opened it; a normal account can message a phone number. This program signs in as the Telegram
account you choose, takes the waiting messages from the database (through the edge function `guest-outreach`, with a shared key: it never
holds the database's service key), sends each one slowly, and reports back. The message carries the hotel bot's link; when the guest taps
Start they are linked and the bot does the reminders, the stay code and the thank-you.

Commands (run from the project root; this uses the `telethon` package, so run it WITHOUT -I:  pip install telethon):
  python execution/telegram_sender.py login      sign in once (asks for the account's phone number, the code Telegram sends, and its password if it has one)
  python execution/telegram_sender.py check      prove the sign-in and the key work: sends "Alejo sender test" to the account's own Saved Messages
  python execution/telegram_sender.py run        keep running: send what is waiting, answer STOP. Leave this window open all day (Ctrl+C stops it)
  python execution/telegram_sender.py once       one round, then exit (for a test)

.env needs: SUPABASE_URL, GUEST_SENDER_KEY (the same key the function was deployed with), TELEGRAM_API_ID and TELEGRAM_API_HASH
(from https://my.telegram.org > API development tools, made by the account's owner). The sign-in is kept in .tmp/ (never committed):
anyone who copies that file can use the account, so keep the PC private.

Care taken so the account is not limited by Telegram: one message per guest, 20 to 50 seconds apart, only a few an hour, never at night
(the database decides the hours and the daily cap), nothing is sent to a number that wrote STOP, and the guest is added to the account's
contacts only for the second it takes to send, then removed. If Telegram says "too many messages", this program stops for hours.
"""
import asyncio
import json
import os
import random
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
STATE = ROOT / ".tmp"
SESSION = STATE / "telegram_sender"                     # Telethon adds .session
CONTACTS = STATE / "telegram_sender_contacts.json"      # who we messaged: Telegram user id -> the database line, to recognise STOP
STOP_WORDS = {"stop", "unsubscribe", "stop messages", "stop please", "please stop"}
GAP = (20, 50)                                           # seconds between two messages
POLL = 30                                                # seconds between two looks at the database
MAX_PER_HOUR = 12                                        # one more guard besides the daily cap the database keeps


def load_env():
    env = {}
    p = ROOT / ".env"
    if p.exists():
        for line in p.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                env[k.strip()] = v.strip().strip('"').strip("'")
    for k in ("SUPABASE_URL", "GUEST_SENDER_KEY", "TELEGRAM_API_ID", "TELEGRAM_API_HASH"):
        env[k] = os.environ.get(k, env.get(k, ""))
    return env


def mask(phone):
    d = "".join(c for c in str(phone) if c.isdigit())
    return "***" + d[-4:] if d else "?"


def api(env, action, **payload):
    """One call to the edge function. Returns the JSON answer; raises on a bad answer."""
    req = urllib.request.Request(
        env["SUPABASE_URL"].rstrip("/") + "/functions/v1/guest-outreach",
        data=json.dumps({"action": action, **payload}).encode(), method="POST",
        headers={"content-type": "application/json", "x-sender-key": env["GUEST_SENDER_KEY"], "user-agent": "alejo-sender/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"the function answered {e.code}" + (" (wrong GUEST_SENDER_KEY?)" if e.code == 401 else "")) from None


def load_contacts():
    try:
        return {int(k): v for k, v in json.loads(CONTACTS.read_text(encoding="utf-8")).items()}
    except Exception:
        return {}


def save_contacts(c):
    STATE.mkdir(exist_ok=True)
    CONTACTS.write_text(json.dumps({str(k): v for k, v in list(c.items())[-2000:]}), encoding="utf-8")


async def deliver(client, item):
    """Sends one message. Returns (status, telegram_user_id, note); status is what `done` expects (sent, not_on_telegram, bad_number, retry, failed)."""
    from telethon import errors, functions, types
    try:
        res = await client(functions.contacts.ImportContactsRequest(
            [types.InputPhoneContact(client_id=int(item["id"]), phone=item["phone"], first_name="Guest", last_name=str(item["id"]))]))
        if not res.users:
            return "not_on_telegram", None, "this number is not on Telegram"
        user = res.users[0]
        try:
            await client.send_message(user, item["text"], link_preview=False)
        finally:
            try:
                await client(functions.contacts.DeleteContactsRequest(id=[user]))     # the account's contact list stays clean
            except Exception:
                pass
        return "sent", user.id, None
    except errors.PhoneNumberInvalidError:
        return "bad_number", None, "Telegram says the number is invalid"
    except errors.UserPrivacyRestrictedError:
        return "failed", None, "the guest does not accept messages from people they do not know"
    except errors.PeerFloodError:
        return "retry", None, "PEER_FLOOD"
    except errors.FloodWaitError as e:
        return "retry", None, f"FLOOD_WAIT {int(getattr(e, 'seconds', 60))}"
    except Exception as e:                                # never put the message or the number in the note
        return "retry", None, type(e).__name__


async def one_round(client, env, state, limit=3):
    """Claims what may be sent now and sends it. Returns how many were sent."""
    got = api(env, "claim", limit=limit)
    sent = 0
    for item in got.get("items", []):
        if len(state["hour"]) >= MAX_PER_HOUR and asyncio.get_running_loop().time() - state["hour"][0] < 3600:
            api(env, "done", id=item["id"], status="retry", note="hourly guard")
            continue
        status, uid, note = await deliver(client, item)
        api(env, "done", id=item["id"], status=status, note=note)
        print(f"{mask(item['phone'])}: {status}" + (f" ({note})" if note else ""), flush=True)
        if status == "sent":
            sent += 1
            state["hour"] = (state["hour"] + [asyncio.get_running_loop().time()])[-MAX_PER_HOUR:]
            if uid:
                state["contacts"][uid] = item["id"]
                save_contacts(state["contacts"])
        if note == "PEER_FLOOD":
            print("Telegram says too many first messages. Pausing for 6 hours.", flush=True)
            await asyncio.sleep(6 * 3600)
            break
        if note and note.startswith("FLOOD_WAIT"):
            await asyncio.sleep(min(int(note.split()[1]) + 5, 3600))
            break
        await asyncio.sleep(random.uniform(*GAP))
    return sent


async def connect(env):
    from telethon import TelegramClient
    if not env["TELEGRAM_API_ID"] or not env["TELEGRAM_API_HASH"]:
        sys.exit("Put TELEGRAM_API_ID and TELEGRAM_API_HASH in .env (from https://my.telegram.org > API development tools).")
    STATE.mkdir(exist_ok=True)
    return TelegramClient(str(SESSION), int(env["TELEGRAM_API_ID"]), env["TELEGRAM_API_HASH"])


async def main(cmd):
    env = load_env()
    client = await connect(env)
    if cmd == "login":
        await client.start()                              # asks for the phone, the code and the password, in this window
        me = await client.get_me()
        print(f"Signed in as {me.first_name or ''} {me.last_name or ''}".strip() + ". You can close this window and run: python execution/telegram_sender.py check")
        await client.disconnect()
        return
    await client.connect()
    if not await client.is_user_authorized():
        sys.exit("Not signed in yet. Run: python execution/telegram_sender.py login")
    if not env["SUPABASE_URL"] or not env["GUEST_SENDER_KEY"]:
        sys.exit("Put SUPABASE_URL and GUEST_SENDER_KEY in .env.")
    if cmd == "check":
        me = await client.get_me()
        api(env, "ping")                                   # raises "wrong GUEST_SENDER_KEY?" when the key does not match the deployed function
        await client.send_message("me", "Alejo sender test: the sign-in works.")
        print(f"Signed in as {me.first_name or ''}. A test message is in this account's Saved Messages, and the database key works.")
        await client.disconnect()
        return
    state = {"hour": [], "contacts": load_contacts()}
    from telethon import events

    @client.on(events.NewMessage(incoming=True))
    async def on_message(event):                          # only guests we messaged; the account's own chats are left alone
        if not event.is_private or event.sender_id not in state["contacts"]:
            return
        if (event.raw_text or "").strip().lower().strip(".!") in STOP_WORDS:
            try:
                api(env, "optout", id=state["contacts"][event.sender_id])
                await event.reply("Okay. You will not get any more messages from us.")
                print("a guest wrote STOP: recorded", flush=True)
            except Exception as e:
                print("could not record STOP:", e, flush=True)

    print("Sender running. Leave this window open. Ctrl+C stops it.", flush=True)
    try:
        while True:
            try:
                await one_round(client, env, state)
            except Exception as e:
                print("round failed:", e, flush=True)
            if cmd == "once":
                break
            await asyncio.sleep(POLL)
    finally:
        await client.disconnect()


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in ("login", "check", "run", "once"):
        sys.exit(__doc__)
    try:
        asyncio.run(main(sys.argv[1]))
    except KeyboardInterrupt:
        print("Stopped.")
