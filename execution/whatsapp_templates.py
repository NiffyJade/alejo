"""The WhatsApp message templates Alejo sends by itself (reminders, confirmation, thank-you), kept at Meta for approval.

  python -I -X utf8 execution/whatsapp_templates.py status            what Meta says about each template (PENDING / APPROVED / REJECTED)
  python -I -X utf8 execution/whatsapp_templates.py submit            send the templates in execution/whatsapp_templates.json to Meta for review
  python -I -X utf8 execution/whatsapp_templates.py on  <hotel-slug>  start sending them for that hotel (after Meta approved all four)
  python -I -X utf8 execution/whatsapp_templates.py off <hotel-slug>  stop sending them for that hotel

Why templates: WhatsApp lets a hotel message a guest freely only within 24 hours of the guest's last message. A booking confirmation, the
day-before reminder, the checkout reminder and the thank-you are the hotel speaking first, so each must be a template Meta approved.
Meta usually answers within minutes to a day. A template can come back REJECTED (often for wording that looks like promotion): `status`
shows the reason; reword it in the JSON, delete it in Meta's WhatsApp Manager, and `submit` again.
Needs WHATSAPP_TOKEN in .env with the whatsapp_business_management permission (a "System user" token has it; the Quickstart test token may not).
The token is never printed. `on` needs sql/076_whatsapp_notices.sql applied.
"""
import json
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import supabase_admin as sa  # noqa: E402

HERE = Path(__file__).resolve().parent
ENV = HERE.parent / ".env"
GRAPH = "https://graph.facebook.com/v23.0"


def env(name):
    m = re.search(rf"^{name}=(.+)$", ENV.read_text(encoding="utf-8"), re.M)
    if not m:
        sys.exit(f"{name} is not in .env")
    return m.group(1).strip()


def waba():
    rows = sa.run_sql("select distinct waba_id from whatsapp_numbers where waba_id is not null and active")
    if len(rows) != 1:
        sys.exit("expected exactly one active WhatsApp business account in whatsapp_numbers, found %d" % len(rows))
    return rows[0]["waba_id"]


def graph(method, path, body=None):
    req = urllib.request.Request(GRAPH + path, None if body is None else json.dumps(body).encode(),
                                 {"Authorization": "Bearer " + env("WHATSAPP_TOKEN"), "Content-Type": "application/json"}, method=method)
    try:
        r = urllib.request.urlopen(req, timeout=30)
        return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.load(e)
        except Exception:
            return e.code, {}


def existing():
    status, out = graph("GET", f"/{waba()}/message_templates?fields=name,status,category,language,rejected_reason&limit=100")
    if status != 200:
        e = out.get("error", {})
        sys.exit(f"Meta said {status}: {e.get('message', 'no detail')} (code {e.get('code')})")
    return {(t["name"], t["language"]): t for t in out.get("data", [])}


def templates():
    return json.loads((HERE / "whatsapp_templates.json").read_text(encoding="utf-8"))


def show_status():
    have = existing()
    for t in templates():
        h = have.get((t["name"], t["language"]))
        print(f"{t['name']:<20} {h['status'] if h else 'not submitted':<14}" + (f" {h.get('rejected_reason')}" if h and h.get("rejected_reason") not in (None, "NONE") else ""))


def submit():
    have = existing()
    for t in templates():
        if (t["name"], t["language"]) in have:
            print(f"{t['name']:<20} already at Meta ({have[(t['name'], t['language'])]['status']})")
            continue
        comps = [{"type": "BODY", "text": t["body"], "example": {"body_text": [t["examples"]]}}]
        if t.get("buttons"):
            comps.append({"type": "BUTTONS", "buttons": [{"type": "QUICK_REPLY", "text": b["text"]} for b in t["buttons"]]})
        status, out = graph("POST", f"/{waba()}/message_templates", {"name": t["name"], "language": t["language"], "category": t["category"], "components": comps})
        e = out.get("error", {})
        print(f"{t['name']:<20} " + (f"submitted ({out.get('status', '?')})" if status == 200 else f"FAILED {status}: {e.get('error_user_msg') or e.get('message')}"))


def switch(slug, on):
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,40}", slug):
        sys.exit("give the hotel's slug, for example: deerocket")
    if on:
        have = existing()
        bad = [t["name"] for t in templates() if have.get((t["name"], t["language"]), {}).get("status") != "APPROVED"]
        if bad:
            sys.exit("not switched on: these are not APPROVED yet: " + ", ".join(bad))
    rows = sa.run_sql(f"update whatsapp_numbers n set notices_on = {'true' if on else 'false'} from hotels h where h.id = n.hotel_id and h.slug = '{slug}' returning n.phone_number_id")
    if not rows:
        sys.exit(f"no WhatsApp number for {slug} (is sql/076 applied?)")
    print(f"automatic WhatsApp messages are now {'ON' if on else 'OFF'} for {slug}")


if __name__ == "__main__":
    a = sys.argv[1:]
    if a == ["status"]:
        show_status()
    elif a == ["submit"]:
        submit()
    elif len(a) == 2 and a[0] in ("on", "off"):
        switch(a[1], a[0] == "on")
    else:
        sys.exit(__doc__)
