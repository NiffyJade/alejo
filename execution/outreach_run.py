"""Trigger and watch the cold-outreach workflows, and report lead yield from Supabase.

Usage (from the project root; secrets come from .env and are never printed):
  python execution/outreach_run.py people [--queries "q1|q2"] [--cities Lagos,Abuja] [--kinds "hotel,guest house"] [--limit 20]
                                          [--max-searches 3] [--offset 0] [--max-companies 40] [--max-credits 100]
        LinkedIn owners/MDs -> hotel website -> best inbox -> Supabase (Firecrawl credits; the cap is checked before any call)
  python execution/outreach_run.py source --city Lagos [--per-query 30] [--leads-per-place 0] [--max-usd 1] [--queries "hotel,guest house"]
        Google Maps hotels + website contacts via Apify (Apify FREE plan: $5 a month)
  python execution/outreach_run.py status [people|source]
  python execution/outreach_run.py send [--mode dry|test] [--per-run 3] [--test-to you@example.com]
        dry = preview the emails, nothing sent or saved; test = really send to --test-to (leads are not advanced)
  python execution/outreach_run.py report
"""
import argparse
import json
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")      # hotel names contain characters the Windows console cannot print
FLOWS ={"source": ("Alejo Outreach - Lead Sourcing", "OUTREACH_SOURCING_PATH"),
         "people": ("Alejo Outreach - People to Leads", "OUTREACH_PEOPLE_PATH"),
         "send": ("Alejo Outreach - Sender", "OUTREACH_SEND_PATH"),
         "summary": ("Alejo Outreach - Daily Summary", "OUTREACH_SUMMARY_PATH")}


def env():
    out = {}
    for line in (ROOT / ".env").read_text(encoding="utf-8").splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


E = env()


def n8n(path):
    req = urllib.request.Request(E["N8N_BASE_URL"] + "/api/v1" + path, headers={"X-N8N-API-KEY": E["N8N_API_KEY"]})
    return json.load(urllib.request.urlopen(req, timeout=90))


def workflow_id(name):
    for w in n8n("/workflows?limit=250")["data"]:
        if w["name"] == name:
            return w["id"]
    sys.exit(f"workflow '{name}' not found; run execution/build_outreach_workflows.py --activate")


def sql(query):
    r = subprocess.run([sys.executable, "-I", str(ROOT / "execution" / "supabase_admin.py"), "query", query],
                       capture_output=True, text=True, cwd=ROOT)
    return json.loads(r.stdout.strip().splitlines()[-1]) if r.returncode == 0 and r.stdout.strip() else r.stdout + r.stderr


def latest(wid):
    ex = n8n(f"/executions?workflowId={wid}&limit=1")["data"]
    return ex[0] if ex else None


def status(kind="people"):
    wid = workflow_id(FLOWS[kind][0])
    for e in n8n(f"/executions?workflowId={wid}&limit=5")["data"]:
        print(e["id"], e["status"], e.get("startedAt"), "->", e.get("stoppedAt"))


def trigger(kind, body):
    """POST the webhook, wait for the NEW execution (not the previous one) to finish, return its id."""
    name, path_key = FLOWS[kind]
    wid = workflow_id(name)
    before = latest(wid)
    before_id = int(before["id"]) if before else 0
    req = urllib.request.Request(E["N8N_BASE_URL"] + "/webhook/" + E[path_key], data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"}, method="POST")
    urllib.request.urlopen(req, timeout=60).read()
    print("started:", name, "|", json.dumps(body)[:300])
    seen = None
    while True:
        time.sleep(15)
        ex = latest(wid)
        if not ex or int(ex["id"]) <= before_id:
            continue
        if ex["status"] != seen:
            seen = ex["status"]
            print(time.strftime("%H:%M:%S"), ex["id"], seen)
        if ex["status"] not in ("running", "new", "waiting"):
            return ex["id"], ex["status"]


def node_json(exec_id, node):
    d = n8n(f"/executions/{exec_id}?includeData=true")
    rd = (d.get("data") or {}).get("resultData") or {}
    err = rd.get("error")
    if err:
        print("ERROR in", rd.get("lastNodeExecuted"), ":", (err.get("message") or "")[:400])
    try:
        return rd["runData"][node][0]["data"]["main"][0][0]["json"]
    except (KeyError, IndexError, TypeError):
        return None


def source(a):
    body = {"city": a.city, "per_query": a.per_query, "leads_per_place": a.leads_per_place, "max_usd": a.max_usd,
            "queries": [q.strip() for q in a.queries.split(",") if q.strip()]}
    print(trigger("source", body))


def people(a):
    body = {"limit": a.limit, "max_searches": a.max_searches, "offset": a.offset, "max_companies": a.max_companies,
            "max_credits": a.max_credits}
    if a.site_search:
        body["site_search"] = True                              # paid: 2 Firecrawl credits per hotel to look its website up
    if a.campaign != "main":
        body.update(campaign=a.campaign, status="queued")      # reviewed, then released: nothing is emailed straight from sourcing
    if a.queries:
        body["queries"] = [q.strip() for q in a.queries.split("|") if q.strip()]
    if a.cities:
        body["cities"] = [c.strip() for c in a.cities.split(",") if c.strip()]
    if a.kinds:
        body["kinds"] = [k.strip() for k in a.kinds.split(",") if k.strip()]
    exec_id, st = trigger("people", body)
    print("finished:", exec_id, st)
    out = node_json(exec_id, "Pick website and emails")
    if out:
        print(json.dumps(out["stats"], indent=1, ensure_ascii=False))
    else:
        p = node_json(exec_id, "Parse people")
        if p:
            print("no hotels parsed:", json.dumps(p.get("stats")))


def n8n_post(path):
    req = urllib.request.Request(E["N8N_BASE_URL"] + "/api/v1" + path, data=b"{}", method="POST",
                                 headers={"X-N8N-API-KEY": E["N8N_API_KEY"], "Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(req, timeout=60))


def node_items(exec_id, node):
    d = n8n(f"/executions/{exec_id}?includeData=true")
    rd = (d.get("data") or {}).get("resultData") or {}
    if rd.get("error"):
        print("ERROR in", rd.get("lastNodeExecuted"), ":", (rd["error"].get("message") or "")[:400])
    try:
        return [i["json"] for i in rd["runData"][node][0]["data"]["main"][0]]
    except (KeyError, IndexError, TypeError):
        return []


def send(a):
    """Preview ('dry': nothing is sent or saved) or test ('test': real Gmail send to --test-to, leads NOT advanced) the Sender.
    The Sender stays inactive; it is switched on only for the duration of this call."""
    wid = workflow_id(FLOWS["send"][0])
    was_active = n8n(f"/workflows/{wid}").get("active")
    if not was_active:
        n8n_post(f"/workflows/{wid}/activate")
    try:
        body = {"mode": a.mode, "per_run": a.per_run}
        if a.test_to:
            body["test_to"] = a.test_to
        exec_id, st = trigger("send", body)
    finally:
        if not was_active:
            n8n_post(f"/workflows/{wid}/deactivate")
    print("finished:", exec_id, st)
    for m in node_items(exec_id, "Compose"):
        print("=" * 78)
        print("TO:", m.get("real_to"), "| step", m.get("step"), "| hotel:", m.get("hotel"), "| mode:", m.get("mode"))
        print("SUBJECT:", m.get("subject"))
        print(m.get("body"))
    plan = node_items(exec_id, "Plan batch")
    if plan:
        print("=" * 78, "\nplan:", plan[0])


def summary():
    """Post the outreach summary to Slack now (also what the 4:30pm weekday schedule does)."""
    exec_id, st = trigger("summary", {})
    print("finished:", exec_id, st)
    if not E.get("SLACK_OUTREACH_CHANNEL_ID"):
        print("(nothing was posted: SLACK_OUTREACH_CHANNEL_ID is not set; run slack-setup after creating the channel)")


def slack_setup(a):
    """Find the Slack channel by name (the bot must already be IN it), save its id to .env and refresh the Notify workflow."""
    import re
    sys.path.insert(0, str(ROOT / "execution"))
    from build_n8n_workflows import WF, api
    cred = {"slackApi": {"id": "XO5dLAP11j7wWdRh", "name": "Slack account"}}
    path = "tmp-slack-" + str(int(time.time()))
    w = WF("TEMP slack channel lookup")
    hook = w.add("Webhook", "n8n-nodes-base.webhook", {"httpMethod": "POST", "path": path, "responseMode": "lastNode", "options": {}},
                 (0, 0), ver=2.1, webhookId=path)
    lst = w.add("Channels", "n8n-nodes-base.slack", {"authentication": "accessToken", "resource": "channel", "operation": "getAll",
                "returnAll": False, "limit": 200, "filters": {"excludeArchived": True}}, (240, 0), ver=2.2, creds=cred, onError="continueRegularOutput")
    fin = w.add("Report", "n8n-nodes-base.code", {"jsCode":
                "const items = $input.all().map(i => i.json);\nreturn [{ json: { channels: items.filter(c => c.id).map(c => ({ id: c.id, name: c.name, member: c.is_member })) } }];"},
                (480, 0), ver=2)
    w.chain(hook, lst, fin)
    wid = api("POST", "/workflows", w.body())["id"]
    try:
        api("POST", f"/workflows/{wid}/activate")
        req = urllib.request.Request(E["N8N_BASE_URL"] + "/webhook/" + path, data=b"{}", headers={"Content-Type": "application/json"}, method="POST")
        out = json.loads(urllib.request.urlopen(req, timeout=120).read().decode())
    finally:
        try:
            api("POST", f"/workflows/{wid}/deactivate")
        except SystemExit:
            pass
        urllib.request.urlopen(urllib.request.Request(E["N8N_BASE_URL"] + "/api/v1/workflows/" + wid, method="DELETE",
                               headers={"X-N8N-API-KEY": E["N8N_API_KEY"]}), timeout=30)
    chans = (out[0] if isinstance(out, list) else out).get("channels", [])
    want = a.channel.lstrip("#").lower()
    hit = next((c for c in chans if c["name"].lower() == want), None)
    if not hit:
        sys.exit(f"channel #{want} not found. Channels the bot can see: " + ", ".join("#" + c["name"] for c in chans))
    if not hit["member"]:
        sys.exit(f"#{want} exists but the bot is not in it. In Slack open the channel and run /invite @<your bot name>, then run this again.")
    env_path = ROOT / ".env"
    text = env_path.read_text(encoding="utf-8")
    line = f"SLACK_OUTREACH_CHANNEL_ID={hit['id']}"
    text = re.sub(r"^SLACK_OUTREACH_CHANNEL_ID=.*$", line, text, flags=re.M) if re.search(r"^SLACK_OUTREACH_CHANNEL_ID=", text, re.M) else text.rstrip("\n") + "\n" + line + "\n"
    env_path.write_text(text, encoding="utf-8")
    E["SLACK_OUTREACH_CHANNEL_ID"] = hit["id"]
    subprocess.run([sys.executable, str(ROOT / "execution" / "build_outreach_workflows.py"), "--only", "none"], cwd=ROOT, check=True)
    print(f"Slack channel #{hit['name']} ({hit['id']}) saved; Notify workflow refreshed. Posting a first summary...")
    summary()


SHEET_OYO = "1_vQeE3CFqrtq42RyY0hB8bgWxMO0_Sy0x2gLN4EU6I4"      # Google Sheet "Oyo State Lead Gen", Sheet1


def read_sheet(sheet_id):
    """Read a Google Sheet's first tab through the n8n Google Sheets credential (read-only, throwaway workflow)."""
    sys.path.insert(0, str(ROOT / "execution"))
    from build_n8n_workflows import WF, api
    src = api("GET", "/workflows/10FInQRkwMnf34wF")           # the old "Oyo state Lead Gen" workflow already holds the credential
    cred = [n for n in src["nodes"] if "googleSheets" in n["type"]][0]["credentials"]
    path = "tmp-sheet-" + str(int(time.time()))
    w = WF("TEMP read sheet")
    hook = w.add("Webhook", "n8n-nodes-base.webhook", {"httpMethod": "POST", "path": path, "responseMode": "lastNode", "options": {}},
                 (0, 0), ver=2.1, webhookId=path)
    rd = w.add("Read sheet", "n8n-nodes-base.googleSheets", {"resource": "sheet", "operation": "read",
               "documentId": {"__rl": True, "value": sheet_id, "mode": "id"}, "sheetName": {"__rl": True, "value": "gid=0", "mode": "id"},
               "options": {}}, (240, 0), ver=4.5, creds=cred, onError="continueRegularOutput")
    pack = w.add("Pack", "n8n-nodes-base.code", {"jsCode": "return [{ json: { rows: $input.all().map(i => i.json) } }];"}, (480, 0), ver=2)
    w.chain(hook, rd, pack)
    wid = api("POST", "/workflows", w.body())["id"]
    try:
        api("POST", f"/workflows/{wid}/activate")
        req = urllib.request.Request(E["N8N_BASE_URL"] + "/webhook/" + path, data=b"{}", headers={"Content-Type": "application/json"}, method="POST")
        out = json.loads(urllib.request.urlopen(req, timeout=180).read().decode())
    finally:
        try:
            api("POST", f"/workflows/{wid}/deactivate")
        except SystemExit:
            pass
        urllib.request.urlopen(urllib.request.Request(E["N8N_BASE_URL"] + "/api/v1/workflows/" + wid, method="DELETE",
                               headers={"X-N8N-API-KEY": E["N8N_API_KEY"]}), timeout=30)
    rows = (out[0] if isinstance(out, list) else out).get("rows", [])
    if rows and rows[0].get("error"):
        sys.exit("could not read the sheet: " + json.dumps(rows[0])[:300])
    return rows


def sb_post(table, rows, prefer, on_conflict):
    req = urllib.request.Request(E["SUPABASE_URL"].rstrip("/") + f"/rest/v1/{table}?on_conflict={on_conflict}", data=json.dumps(rows).encode(),
                                 method="POST", headers={"apikey": E["SUPABASE_SERVICE_KEY"], "Authorization": "Bearer " + E["SUPABASE_SERVICE_KEY"],
                                                         "Content-Type": "application/json", "Prefer": prefer})
    try:
        urllib.request.urlopen(req, timeout=60).read()
    except urllib.error.HTTPError as e:
        sys.exit(f"Supabase {table}: HTTP {e.code} {e.read().decode()[:300]}")


def import_sheet(a):
    """Google-Maps sheet -> independent lodging with its OWN website -> email scraped from the site (free) -> queued leads (campaign 'oyo').
    Nothing is sent until `release`. These leads have no person's name, so the Sender greets the hotel's team."""
    import concurrent.futures as cf
    import hashlib
    import re
    import ssl
    import urllib.parse
    rows = read_sheet(a.sheet)
    g = lambda r, k: str(r.get(k) or "").strip()
    LODGING = re.compile(r"(hotel|guest ?house|resort|lodg|motel|\binn\b|apartment|bed (and|&) breakfast|hostel|extended stay|suite|villa|residen|chalet)", re.I)
    CHAIN = re.compile(r"(radisson|marriott|hilton|sheraton|\bibis\b|accor|hyatt|best western|\bbwc\b|ihg|intercontinental|four points|m[oö]venpick|wyndham|protea|golden tulip|transcorp|eko hotel|federal palace|southern sun|kempinski|sofitel|novotel|holiday inn|crowne plaza|le meridien|\bbon hotel|louvre|citiq)", re.I)
    SOCIAL = re.compile(r"(facebook|instagram|wa\.me|linktr|booking\.com|tripadvisor|hotels\.ng|google\.com|ai\.studio|blogspot|wixsite|wordpress\.com)", re.I)
    lodging = [r for r in rows if LODGING.search(g(r, "Category") + " " + g(r, "Business Name")) and not CHAIN.search(g(r, "Business Name"))]
    sites = [r for r in lodging if g(r, "Website") and not SOCIAL.search(g(r, "Website"))]
    print(f"sheet rows {len(rows)} | independent lodging {len(lodging)} | with their own website {len(sites)}")

    EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}")
    JUNK = re.compile(r"(sentry|wixpress|example\.|domain\.com|yourdomain|your-?email|@2x|\.(png|jpe?g|webp|gif|svg|css|js)$|noreply|no-reply|donotreply|godaddy|wordpress|privacy|abuse|webmaster|postmaster|unsubscribe|email\.com$|test@|name@|user@|john@|jane@|schema\.org|w3\.org)", re.I)
    FREE = re.compile(r"^(gmail|yahoo|ymail|outlook|hotmail|live|icloud|proton|protonmail|aol|rocketmail)\.", re.I)
    ROLE = r"(info|reservations?|booking|bookings|reception|enquir(?:y|ies)|contact|sales|hello|stay|frontdesk|admin|manager|gm|md|ceo|spa|events|marketing|support|care|service|guest|concierge|stays|book)"
    ctx = ssl.create_default_context()
    ctx.check_hostname, ctx.verify_mode = False, ssl.CERT_NONE

    def fetch(url):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "AlejoBot/1.0 (+https://alejo-nine.vercel.app)", "Accept": "text/html"})
            return urllib.request.urlopen(req, timeout=12, context=ctx).read(400_000).decode("utf-8", "replace")
        except Exception:
            return ""

    def emails_in(html):
        t = re.sub(r"\s*[\[(]\s*at\s*[\])]\s*", "@", html, flags=re.I)
        t = re.sub(r"\s*[\[(]\s*dot\s*[\])]\s*", ".", t, flags=re.I)
        t = t.replace("&#64;", "@").replace("&commat;", "@").replace("%40", "@")
        out = []
        for e in EMAIL.findall(t):
            e = e.lower()
            m = re.match(r"^\d{2,}(" + ROLE + r"[a-z0-9._-]*@.+)$", e)
            e = (m.group(1) if m else e).lstrip(".-_")
            if not JUNK.search(e) and re.match(r"^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$", e) and e not in out:
                out.append(e)
        return out

    def reg(host):
        p = host.lower().replace("www.", "").split(".")
        return ".".join(p[-3:]) if len(p) >= 3 and p[-2] in ("com", "co", "org", "net", "gov", "edu", "ac") and len(p[-1]) == 2 else ".".join(p[-2:])

    def scrape(r):
        site = g(r, "Website")
        if not site.startswith("http"):
            site = "http://" + site
        host = urllib.parse.urlparse(site).netloc
        html = fetch(site)
        found = emails_in(html)
        if not found:
            links = re.findall(r"href=[\"']([^\"'#]*contact[^\"'#]*)[\"']", html, flags=re.I)[:2] or ["/contact", "/contact-us"]
            for l in links:
                found = emails_in(fetch(urllib.parse.urljoin(site, l)))
                if found:
                    break
        best = None
        for e in found[:8]:
            local, dom = e.split("@")
            s = 3 if reg(dom) == reg(host) else (1 if FREE.search(dom) else -2)
            s += 3 if re.match(r"^(reservations?|bookings?|book|stay|stays)$", local) else (2 if re.match(r"^(info|contact|hello|enquir(?:y|ies)|reception|frontdesk|manager|gm|md|ceo|sales)$", local) else 0)
            s -= 1 if re.match(r"^(support|care|hr|careers?|jobs?|press|media|spa|events|marketing|admin)$", local) else 0
            if best is None or s > best[0]:
                best = (s, e)
        return r, found, (best[1] if best else "")

    def has_mx(email):
        dom = email.split("@")[1]
        if FREE.search(dom):
            return True
        try:
            out = subprocess.run(["nslookup", "-type=MX", dom], capture_output=True, text=True, timeout=15).stdout
            return "mail exchanger" in out.lower()
        except Exception:
            return False

    with cf.ThreadPoolExecutor(8) as ex:
        scraped = list(ex.map(scrape, sites))
    with_email = [(r, f, b) for r, f, b in scraped if b]
    print(f"emails found on {len(with_email)} of {len(sites)} sites")
    with cf.ThreadPoolExecutor(8) as ex:
        mx_ok = list(ex.map(lambda t: has_mx(t[2]), with_email))
    keep, seen, no_mx, dup = [], set(), 0, 0
    for (r, f, b), ok in zip(with_email, mx_ok):
        if not ok:
            no_mx += 1
        elif b in seen:
            dup += 1
        else:
            seen.add(b)
            keep.append((r, f, b))
    print(f"dropped: {no_mx} with no working mail server, {dup} duplicate address | importing {len(keep)}")

    places, leads = [], []
    for r, f, b in keep:
        pid = "sheet:" + hashlib.sha1((g(r, "Google Maps URL") or (g(r, "Business Name") + g(r, "Town"))).encode()).hexdigest()[:16]
        places.append({"place_id": pid, "name": g(r, "Business Name"), "city": g(r, "Town"), "address": g(r, "Address"), "website": g(r, "Website"),
                       "phone": g(r, "Phone"), "generic_emails": f[:8],
                       "raw": {"source": "google-sheet", "sheet": a.sheet, "category": g(r, "Category"), "rating": g(r, "Rating"), "maps_url": g(r, "Google Maps URL")}})
        leads.append({"place_id": pid, "kind": "generic", "contact_name": "", "contact_title": "", "contact_email": b, "email_status": "unknown",
                      "contact_linkedin": "", "status": "queued", "campaign": a.campaign, "notes": "hotel inbox (sheet)"})
    if keep:
        sb_post("outreach_places", places, "resolution=merge-duplicates,return=minimal", "place_id")
        sb_post("outreach_leads", leads, "resolution=ignore-duplicates,return=minimal", "place_id,contact_email")
    print(f"saved {len(leads)} leads as 'queued' (campaign {a.campaign}); nothing is sent until you run: outreach_run.py release --campaign {a.campaign}")
    for r, f, b in keep:
        print("  ", g(r, "Business Name")[:34].ljust(35), g(r, "Town")[:10].ljust(11), b)


def review(a):
    """Check the queued leads of a campaign against everything else before release: drop an inbox or hotel domain that another campaign
    already emailed (or that is suppressed), drop a second lead for the same domain, and list what is left."""
    import re
    rows = sb_req("GET", f"outreach_leads?select=id,contact_name,contact_title,contact_email,notes,place_id,outreach_places(name,website)&campaign=eq.{a.campaign}&status=eq.queued&order=created_at")
    others = sb_req("GET", f"outreach_leads?select=contact_email,status,campaign,outreach_places(website)&campaign=neq.{a.campaign}&limit=5000")
    supp = {r["email"].lower() for r in sb_req("GET", "outreach_suppressions?select=email&limit=5000")}
    dom = lambda u: re.sub(r"^https?://(www\.)?", "", (u or "").lower()).split("/")[0]
    used_mail = {o["contact_email"].lower() for o in others if o["status"] not in ("rejected",)}
    used_dom = {dom((o.get("outreach_places") or {}).get("website")) for o in others if o["status"] not in ("rejected",)} - {""}
    seen, keep, drop = set(), [], []
    for r in rows:
        e = r["contact_email"].lower()
        d = dom((r.get("outreach_places") or {}).get("website"))
        why = ("suppressed" if e in supp else "inbox already used in another campaign" if e in used_mail
               else "hotel already contacted in another campaign" if d and d in used_dom
               else "duplicate hotel in this batch" if d in seen else "")
        if why:
            drop.append((r, why))
        else:
            seen.add(d)
            keep.append(r)
    for r, why in drop:
        sb_req("PATCH", f"outreach_leads?id=eq.{r['id']}", {"status": "rejected", "notes": why}, "return=minimal")
    print(f"campaign '{a.campaign}': {len(keep)} to release, {len(drop)} rejected")
    for r, why in drop:
        print("  REJECT", r["contact_email"], "-", why)
    for r in keep:
        print("  keep  ", (r["contact_name"] or "")[:22].ljust(23), (r["contact_title"] or "")[:28].ljust(29), ((r.get("outreach_places") or {}).get("name") or "")[:30].ljust(31), r["contact_email"], f"[{r['notes']}]")


def release(a):
    """Let queued leads of a campaign be emailed by the Sender (queued -> new)."""
    n = sql(f"select count(*) as n from outreach_leads where campaign = '{a.campaign}' and status = 'queued'")[0]["n"]
    sql(f"update outreach_leads set status = 'new' where campaign = '{a.campaign}' and status = 'queued'")
    print(f"released {n} leads of campaign '{a.campaign}' to the Sender")


def sb_req(method, path, body=None, prefer=None):
    headers = {"apikey": E["SUPABASE_SERVICE_KEY"], "Authorization": "Bearer " + E["SUPABASE_SERVICE_KEY"], "Content-Type": "application/json"}
    if prefer:
        headers["Prefer"] = prefer
    req = urllib.request.Request(E["SUPABASE_URL"].rstrip("/") + "/rest/v1/" + path, method=method, headers=headers,
                                 data=json.dumps(body).encode() if body is not None else None)
    try:
        raw = urllib.request.urlopen(req, timeout=90).read()
    except urllib.error.HTTPError as e:
        sys.exit(f"Supabase {method} {path[:60]}: HTTP {e.code} {e.read().decode()[:300]}")
    return json.loads(raw) if raw else None


def adopt(a):
    """Review the unreviewed Google Maps hotel inboxes (campaign 'main', generic, status 'new': the Apify scrapes and the first Lagos 36),
    keep ONE good inbox per hotel and queue it into a campaign. Everything else is marked 'rejected' with the reason, so it never resurfaces.
    Nothing is sent until `release --campaign <name>`."""
    import concurrent.futures as cf
    import re
    from collections import Counter, defaultdict
    LODGING = re.compile(r"(hotel|guest ?house|resort|lodg|motel|\binn\b|apartment|serviced|accommodation|bed (and|&) breakfast|hostel|extended stay|suite|villa|residen|chalet)", re.I)
    CHAIN = re.compile(r"(radisson|marriott|hilton|sheraton|\bibis\b|accor|hyatt|best western|\bbwc\b|ihg|intercontinental|four points|m.venpick|wyndham|protea|golden tulip|transcorp|eko hotel|federal palace|southern sun|kempinski|sofitel|novotel|holiday inn|crowne plaza|le meridien|\bbon hotel|louvre|citiq|\bnordic\b|lagos continental|sheraton|radisson)", re.I)
    SOCIAL = re.compile(r"(facebook|instagram|wa\.me|linktr|booking\.com|tripadvisor|hotels\.ng|google\.com|ai\.studio|blogspot|wixsite|wordpress\.com)", re.I)
    FREE = re.compile(r"^(gmail|yahoo|ymail|outlook|hotmail|live|icloud|proton|protonmail|aol|rocketmail)\.", re.I)
    JUNK = re.compile(r"(sentry|wixpress|example\.|domain\.com|yourdomain|@2x|noreply|no-reply|donotreply|godaddy|privacy|abuse|webmaster|postmaster|unsubscribe|email\.com$|test@|name@|user@|schema\.org)", re.I)
    ROLE = r"(info|reservations?|booking|bookings|reception|enquir(?:y|ies)|contact|sales|hello|stay|frontdesk|admin|manager|gm|md|ceo|spa|events|marketing|support|care|service|guest|guests|concierge|stays|book)"

    def reg(host):
        p = (host or "").lower().replace("www.", "").split("/")[0].split(".")
        return ".".join(p[-3:]) if len(p) >= 3 and p[-2] in ("com", "co", "org", "net", "gov", "edu", "ac") and len(p[-1]) == 2 else ".".join(p[-2:])

    def host_of(url):
        return re.sub(r"^https?://", "", (url or "").strip().lower()).split("/")[0]

    def clean(e):
        e = (e or "").strip().lower()
        m = re.match(r"^\d{2,}(" + ROLE + r"[a-z0-9._-]*@.+)$", e)
        return (m.group(1) if m else e).lstrip(".-_")

    def score(e, site_host):
        local, dom = e.split("@")
        s = 3 if reg(dom) == reg(site_host) else (1 if FREE.search(dom) else -2)
        s += 3 if re.match(r"^(reservations?|bookings?|book|stay|stays)$", local) else (2 if re.match(r"^(info|contact|hello|enquir(?:y|ies)|reception|frontdesk|manager|gm|md|ceo|sales)$", local) else 0)
        s -= 1 if re.match(r"^(support|care|hr|careers?|jobs?|press|media|spa|events|marketing|admin)$", local) else 0
        return s

    def has_mx(email):
        """'ok', 'none' (no mail server) or 'own' (mail runs on the hotel's own server: mail.<domain> or the domain itself).
        Audit of 2026-11-18: own-server inboxes bounced far more often (Google Workspace 0 of 12), so they are not queued."""
        dom = email.split("@")[1].lower()
        if FREE.search(dom):
            return "ok"
        try:
            out = subprocess.run(["nslookup", "-type=MX", dom], capture_output=True, text=True, timeout=15).stdout.lower()
        except Exception:
            return "none"
        hosts = re.findall(r"mail exchanger = (\S+)", out)
        if not hosts:
            return "none"
        own = all(h.rstrip(".") in (dom, "mail." + dom, "mx." + dom, "webmail." + dom) for h in hosts)
        return "own" if own else "ok"

    cand = sb_req("GET", "outreach_leads?select=id,place_id,contact_email,outreach_places(name,website,raw)&kind=eq.generic&campaign=eq.main&status=eq.new&order=place_id")
    everything = sb_req("GET", "outreach_leads?select=id,contact_email,status,campaign,kind&limit=5000")
    supp = {r["email"] for r in sb_req("GET", "outreach_suppressions?select=email")}
    used = [r for r in everything if r["kind"] == "person" or r["campaign"] != "main" or r["status"] != "new"]
    used_emails = {r["contact_email"].lower() for r in used} | supp
    used_domains = {reg(r["contact_email"].split("@")[1]) for r in used if not FREE.search(r["contact_email"].split("@")[1])}
    print(f"candidates: {len(cand)} inboxes across {len({c['place_id'] for c in cand})} hotels | already in the pipeline: {len(used_emails)} addresses")

    reject = {}                                   # id -> reason
    by_place = defaultdict(list)
    for c in cand:
        p = c["outreach_places"] or {}
        raw = p.get("raw") or {}
        name, site = p.get("name") or "", p.get("website") or ""
        e = clean(c["contact_email"])
        reason = None
        if "�" in name:
            reason = "name has broken characters"
        elif CHAIN.search(name):
            reason = "chain / not an independent hotel"
        elif not LODGING.search(name + " " + str(raw.get("categoryName") or raw.get("category") or "")):
            reason = "not a hotel or apartment"
        elif SOCIAL.search(site):
            reason = "website is a social/booking page"
        elif not re.match(r"^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$", e) or JUNK.search(e):
            reason = "junk address"
        elif e in used_emails or (not FREE.search(e.split("@")[1]) and reg(e.split("@")[1]) in used_domains):
            reason = "already in the pipeline"
        elif not (reg(e.split("@")[1]) == reg(host_of(site)) or FREE.search(e.split("@")[1])
                  or any(t in reg(e.split("@")[1]).split(".")[0] for t in re.findall(r"[a-z]{4,}", name.lower()) if t not in ("hotel", "hotels", "suites", "guest", "house", "resort", "lodge", "apartments", "lagos", "nigeria"))):
            reason = "email domain unrelated to the hotel"
        if reason:
            reject[c["id"]] = reason
        else:
            by_place[c["place_id"]].append((score(e, host_of(site)), e, c))
    chosen = []
    for pid, opts in by_place.items():
        opts.sort(key=lambda t: -t[0])
        chosen.append(opts[0])
        for s, e, c in opts[1:]:
            reject[c["id"]] = "second inbox at the same hotel"
    with cf.ThreadPoolExecutor(8) as ex:
        ok = list(ex.map(lambda t: has_mx(t[1]), chosen))
    final = []
    seen = set()
    for t, good in zip(chosen, ok):
        if good == "none":
            reject[t[2]["id"]] = "no working mail server"
        elif good == "own":
            reject[t[2]["id"]] = "held: mail runs on the hotel's own server (bounce risk)"
        elif t[1] in seen:
            reject[t[2]["id"]] = "duplicate address"
        else:
            seen.add(t[1])
            final.append(t)
    print("rejected:", dict(Counter(reject.values())))
    print(f"queued into campaign '{a.campaign}': {len(final)} hotels")
    for s, e, c in final:
        if e != c["contact_email"].lower():
            sb_req("PATCH", f"outreach_leads?id=eq.{c['id']}", {"contact_email": e}, "return=minimal")
    for i in range(0, len(final), 40):
        ids = ",".join(t[2]["id"] for t in final[i:i + 40])
        sb_req("PATCH", f"outreach_leads?id=in.({ids})", {"campaign": a.campaign, "status": "queued", "notes": "hotel inbox (google maps)"}, "return=minimal")
    groups = defaultdict(list)
    for rid, why in reject.items():
        groups[why].append(rid)
    for why, ids in groups.items():
        for i in range(0, len(ids), 40):
            sb_req("PATCH", f"outreach_leads?id=in.({','.join(ids[i:i + 40])})", {"status": "rejected", "notes": why}, "return=minimal")
    for s, e, c in final:
        print("  ", ((c["outreach_places"] or {}).get("name") or "")[:36].ljust(37), e)
    print(f"nothing is sent until you run: outreach_run.py release --campaign {a.campaign}")


def export(a):
    """Write every lead to a CSV (Excel-friendly) so it can be reviewed or imported into a sheet. Contains personal data: keep it in .tmp/."""
    import csv
    url = (E["SUPABASE_URL"].rstrip("/") + "/rest/v1/outreach_leads?select=kind,contact_name,contact_title,contact_email,email_status,"
           "contact_linkedin,status,step,last_sent_at,notes,outreach_places(name,city,website,company_linkedin)&order=kind.asc,created_at.asc")
    req = urllib.request.Request(url, headers={"apikey": E["SUPABASE_SERVICE_KEY"], "Authorization": "Bearer " + E["SUPABASE_SERVICE_KEY"]})
    rows = json.load(urllib.request.urlopen(req, timeout=60))
    out = ROOT / ".tmp" / "outreach_leads.csv"
    cols = ["hotel", "city", "website", "person", "title", "email", "email_source", "linkedin", "linkedin_is", "status", "emails_sent", "last_sent_at"]
    with open(out, "w", newline="", encoding="utf-8-sig") as f:
        wr = csv.writer(f)
        wr.writerow(cols)
        for r in rows:
            p = r.get("outreach_places") or {}
            person_li, co_li = r.get("contact_linkedin") or "", p.get("company_linkedin") or ""
            wr.writerow([p.get("name"), p.get("city"), p.get("website"), r.get("contact_name"), r.get("contact_title"), r.get("contact_email"),
                         r.get("notes") or ("hotel inbox" if r["kind"] == "generic" else ""), person_li or co_li,
                         "person" if person_li else ("company page" if co_li else ""), r.get("status"), r.get("step"), r.get("last_sent_at")])
    print(f"{len(rows)} leads written to {out}")


def report():
    print(json.dumps(sql("""
select
  (select count(*) from outreach_places) as places,
  (select count(*) from outreach_leads where kind = 'person') as person_leads,
  (select count(*) from outreach_leads where kind = 'person' and notes = 'matches owner name') as with_owner_name_email,
  (select count(*) from outreach_leads where kind = 'person' and contact_linkedin <> '') as person_leads_with_linkedin,
  (select count(*) from outreach_leads where kind = 'generic') as generic_leads,
  (select count(*) from outreach_ready) as ready_total,
  (select count(*) from outreach_ready where kind = 'person') as ready_person
""")[0], indent=1))


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("source")
    s.add_argument("--city", default="Lagos")
    s.add_argument("--per-query", type=int, default=30)
    s.add_argument("--leads-per-place", type=int, default=0)
    s.add_argument("--max-usd", type=float, default=1)
    s.add_argument("--queries", default="hotel,guest house")
    p = sub.add_parser("people")
    p.add_argument("--queries", default="")
    p.add_argument("--cities", default="")
    p.add_argument("--kinds", default="")
    p.add_argument("--limit", type=int, default=20)
    p.add_argument("--max-searches", type=int, default=3)
    p.add_argument("--offset", type=int, default=0)
    p.add_argument("--max-companies", type=int, default=40)
    p.add_argument("--max-credits", type=int, default=100)
    p.add_argument("--campaign", default="main")
    p.add_argument("--site-search", action="store_true")
    t = sub.add_parser("status")
    t.add_argument("kind", nargs="?", default="people")
    sub.add_parser("report")
    sub.add_parser("export")
    sub.add_parser("summary")
    im = sub.add_parser("import-sheet")
    im.add_argument("--sheet", default=SHEET_OYO)
    im.add_argument("--campaign", default="oyo")
    ad = sub.add_parser("adopt")
    ad.add_argument("--campaign", default="december")
    rv = sub.add_parser("review")
    rv.add_argument("--campaign", default="executives")
    rl = sub.add_parser("release")
    rl.add_argument("--campaign", default="oyo")
    ss = sub.add_parser("slack-setup")
    ss.add_argument("--channel", default="alejo-outreach")
    d = sub.add_parser("send")
    d.add_argument("--mode", choices=["dry", "test"], default="dry")
    d.add_argument("--per-run", type=int, default=3)
    d.add_argument("--test-to", default="")
    args = ap.parse_args()
    {"source": lambda: source(args), "people": lambda: people(args), "send": lambda: send(args),
     "status": lambda: status(args.kind), "report": report, "export": lambda: export(args),
     "summary": summary, "slack-setup": lambda: slack_setup(args), "import-sheet": lambda: import_sheet(args),
     "release": lambda: release(args), "review": lambda: review(args), "adopt": lambda: adopt(args)}[args.cmd]()
