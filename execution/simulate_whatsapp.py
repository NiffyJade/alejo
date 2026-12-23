"""Pretend to be a WhatsApp guest (and a Flutterwave payment) against the LIVE whatsapp-webhook, to test the booking chat end to end.

  import sys; sys.path.insert(0, "execution"); import simulate_whatsapp as w
  w.say("I want to book a studio from 10 to 12 March")      # the guest types; returns what the agent answered
  w.tap("wa_confirm", "Confirm and pay")                    # the guest taps a button
  w.tap_template("wa_rate_5:<booking id>", "Great")         # ... or a button under one of the hotel's template messages
  w.pay(w.last_order()["ref"])                              # Flutterwave tells us the payment went through
  w.cleanup()                                               # delete everything the simulated guest made

Messages are signed with WHATSAPP_APP_SECRET from .env, exactly as Meta signs them. The simulated guest is a number that does not
exist on WhatsApp (234 000 000 0011), so Meta refuses the agent's replies (the failed sends are expected); the replies are still logged
and read back from whatsapp_messages. Staff alerts DO reach the hotel's real Telegram group. Run with python -I -X utf8.
"""
import hashlib
import hmac
import json
import re
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import supabase_admin as sa  # noqa: E402

ENV = Path(__file__).resolve().parent.parent / ".env"
WA_ID = "2340000000011"
NUMBER_ID = "1548644234995868"
SLUG = "deerocket"
BASE = f"https://{sa.REF}.supabase.co/functions/v1"


def _env(name):
    m = re.search(rf"^{name}=(.+)$", ENV.read_text(encoding="utf-8"), re.M)
    if not m:
        sys.exit(f"{name} is not in .env")
    return m.group(1).strip()


def _post(url, body, headers):
    req = urllib.request.Request(url, body, headers)
    try:
        return urllib.request.urlopen(req, timeout=60).status
    except urllib.error.HTTPError as e:
        return e.code


def _rows(q):
    return sa.run_sql(q)


def _now():
    return _rows("select now()::text t")[0]["t"]


def _send(message):
    since = _now()
    body = json.dumps({"object": "whatsapp_business_account", "entry": [{"id": "0", "changes": [{"field": "messages", "value": {
        "messaging_product": "whatsapp", "metadata": {"display_phone_number": "2348113619396", "phone_number_id": NUMBER_ID},
        "contacts": [{"profile": {"name": "Test Guest"}, "wa_id": WA_ID}],
        "messages": [{"from": WA_ID, "id": "wamid.sim" + uuid.uuid4().hex, "timestamp": str(int(time.time())), **message}]}}]}]}).encode()
    sig = "sha256=" + hmac.new(_env("WHATSAPP_APP_SECRET").encode(), body, hashlib.sha256).hexdigest()
    status = _post(f"{BASE}/whatsapp-webhook", body, {"content-type": "application/json", "x-hub-signature-256": sig})
    if status != 200:
        sys.exit(f"webhook answered {status}")
    return since


def _answers(since, wait=45):
    """Wait until the agent has answered, then return what it said since `since`."""
    end = time.time() + wait
    seen = 0
    while time.time() < end:
        time.sleep(2)
        out = _rows(f"select body from whatsapp_messages where wa_id = '{WA_ID}' and direction = 'out' and at > '{since}' order by at")
        if out and len(out) == seen:
            return [r["body"] for r in out]
        seen = len(out)
    return [r["body"] for r in _rows(f"select body from whatsapp_messages where wa_id = '{WA_ID}' and direction = 'out' and at > '{since}' order by at")]


def say(text):
    since = _send({"type": "text", "text": {"body": text}})
    return _answers(since)


def tap(button_id, title):
    since = _send({"type": "interactive", "interactive": {"type": "button_reply", "button_reply": {"id": button_id, "title": title}}})
    return _answers(since)


def tap_template(payload, text):
    """The guest taps a quick-reply button of one of the hotel's template messages (reminder, thank-you ...)."""
    since = _send({"type": "button", "button": {"payload": payload, "text": text}})
    return _answers(since)


def last_order():
    r = _rows(f"select * from whatsapp_orders where wa_id = '{WA_ID}' order by created_at desc limit 1")
    return r[0] if r else None


def pay(ref, amount=None):
    """A successful Flutterwave test payment for this order, proved the way Flutterwave proves it (the secret hash)."""
    o = _rows(f"select amount from whatsapp_orders where ref = '{ref}'")[0]
    body = json.dumps({"event": "charge.completed", "data": {"id": int(time.time() * 1000) % 10**9, "tx_ref": ref, "amount": float(amount if amount is not None else o["amount"]),
                       "currency": "NGN", "status": "successful", "customer": {"name": "Test Guest", "phone_number": "+" + WA_ID}}}).encode()
    since = _now()
    status = _post(f"{BASE}/flutterwave-webhook", body, {"content-type": "application/json", "verif-hash": _env("DEEROCKET_FLUTTERWAVE_SECRET_HASH")})
    time.sleep(6)
    return status, [r["body"] for r in _rows(f"select body from whatsapp_messages where wa_id = '{WA_ID}' and direction = 'out' and at > '{since}' order by at")]


def cleanup():
    """Delete what the simulated guest made. Only rows tied to the simulated number or to its orders."""
    refs = [r["ref"] for r in _rows(f"select ref from whatsapp_orders where wa_id = '{WA_ID}'")]
    q = lambda s: _rows(s)
    lst = ",".join("'" + r + "'" for r in refs) or "''"
    gids = "(select id from guests where phone in ('+" + WA_ID + "', '" + WA_ID + "'))"
    bids = f"(select id from bookings where web_ref in ({lst}))"
    out = {}
    out["payments"] = q(f"delete from booking_payments where booking_id in {bids} returning 1")
    out["bookings"] = q(f"delete from bookings where web_ref in ({lst}) returning 1")
    out["guests"] = q(f"delete from guests where id in {gids} and not exists (select 1 from bookings b where b.guest_id = guests.id) returning 1")
    out["holds"] = q(f"delete from web_holds where token = 'wa-{WA_ID}' returning 1") if _rows("select to_regclass('web_holds') t")[0]["t"] else []
    out["escalations"] = q(f"delete from escalations where caller_phone = '+{WA_ID}' returning 1")
    out["orders"] = q(f"delete from whatsapp_orders where wa_id = '{WA_ID}' returning 1")
    out["drafts"] = q(f"delete from whatsapp_drafts where wa_id = '{WA_ID}' returning 1")
    out["messages"] = q(f"delete from whatsapp_messages where wa_id = '{WA_ID}' returning 1")
    return {k: len(v) for k, v in out.items()}
