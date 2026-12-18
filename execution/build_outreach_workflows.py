"""Create/update the cold-outreach n8n workflows (as INACTIVE drafts unless --activate) via the n8n public API.

Workflows (matched by name, so re-running updates them in place):
  1. Alejo Outreach - Lead Sourcing   (webhook: Google Maps hotels -> contacts -> outreach_places / outreach_leads in Supabase)

Run the sourcing workflow (pilot):
  python execution/build_outreach_workflows.py --activate
  python execution/outreach_run.py source --city Lagos --per-query 30 --max-usd 5

Needs .env: N8N_BASE_URL, N8N_API_KEY, APIFY_API_TOKEN (+ the credentials already in .tmp/n8n_credentials.json). The webhook path is a
secret (OUTREACH_SOURCING_PATH, created here). The n8n host has no Apify community node, so Apify is called over its REST API with a
header credential "Alejo Outreach - Apify token" that this script creates from APIFY_API_TOKEN.
"""
import json
import secrets
import sys

import build_n8n_workflows as base
from build_n8n_workflows import ENV, ROOT, WF, api, code, if_node, upsert

ACTOR = "compass~crawler-google-places"
APIFY_CRED_NAME = "Alejo Outreach - Apify token"
SB = base.SB

ERROR_WF_ID = None          # set in main once "Alejo Outreach - Error Alert" exists; every other workflow then points its errorWorkflow at it
NOTIFY_WF_ID = None         # "Alejo Outreach - Notify": the only place that knows the Slack channel
SLACK_CRED = {"slackApi": {"id": "XO5dLAP11j7wWdRh", "name": "Slack account"}}


class OWF(WF):
    """Workflow with the shared settings: failures go to the error-alert workflow; optional timezone."""
    tz = None

    def body(self):
        b = super().body()
        if self.tz:
            b["settings"]["timezone"] = self.tz
        if ERROR_WF_ID:
            b["settings"]["errorWorkflow"] = ERROR_WF_ID
        return b


WF = OWF


def find_workflow_id(name):
    for x in api("GET", "/workflows?limit=250")["data"]:
        if x["name"] == name:
            return x["id"]
    return None


def notify(w, name, text_js, pos, each=False):
    """Slack post through the shared Notify workflow. `text_js` is JS that returns the message (it runs in a Code node, so it can read
    other nodes' output); an empty string means "say nothing". each=True runs once per incoming item (the text must then never be empty).
    Fire-and-forget: a Slack problem never stops sending or replies. Returns (first_node, last_node)."""
    mode = "runOnceForEachItem" if each else "runOnceForAllItems"
    if each:
        js = "const text = (() => {\n" + text_js.strip() + "\n})();\nreturn { json: { text } };"
    else:
        js = "const text = (() => {\n" + text_js.strip() + "\n})();\nreturn text ? [{ json: { text } }] : [];"
    first = w.add(name + " (text)", "n8n-nodes-base.code", {"mode": mode, "jsCode": js}, pos, ver=2)
    last = w.add(name + " (Slack)", "n8n-nodes-base.executeWorkflow", {
        "source": "database", "workflowId": {"__rl": True, "value": NOTIFY_WF_ID or "NOTIFY_NOT_BUILT", "mode": "id"},
        "options": {"waitForSubWorkflow": False}}, (pos[0] + 240, pos[1]), ver=1.2, onError="continueRegularOutput")
    w.link(first, last)
    return first, last


def path_secret(key, prefix):
    val = ENV.get(key)
    if not val:
        val = prefix + secrets.token_urlsafe(18)
        with open(ROOT / ".env", "a", encoding="utf-8") as f:
            f.write(f"{key}={val}\n")
        ENV[key] = val
        print("created", key, "in .env")
    return val


def header_credential(name, env_key):
    """An n8n 'Authorization: Bearer <token>' credential built from a .env value (created once, reused by name)."""
    token = ENV.get(env_key)
    if not token:
        sys.exit(f"{env_key} is missing from .env")
    for c in api("GET", "/credentials?limit=250")["data"]:
        if c["name"] == name:
            return {"httpHeaderAuth": {"id": c["id"], "name": name}}
    r = api("POST", "/credentials", {"name": name, "type": "httpHeaderAuth",
                                     "data": {"name": "Authorization", "value": "Bearer " + token}})
    print("created credential:", name)
    return {"httpHeaderAuth": {"id": r["id"], "name": name}}


def apify_credential():
    return header_credential(APIFY_CRED_NAME, "APIFY_API_TOKEN")


def apify_http(w, name, method, url, pos, cred, body=None):
    p = {"method": method, "url": url, "authentication": "genericCredentialType", "genericAuthType": "httpHeaderAuth",
         "options": {"timeout": 60000}}
    if body is not None:
        p.update(sendBody=True, specifyBody="json", jsonBody=body)
    return w.add(name, "n8n-nodes-base.httpRequest", p, pos, ver=4.2, creds=cred)


def lead_sourcing():
    cred = apify_credential()
    w = WF("Alejo Outreach - Lead Sourcing")
    hook = w.add("Webhook", "n8n-nodes-base.webhook",
                 {"httpMethod": "POST", "path": path_secret("OUTREACH_SOURCING_PATH", "alejo-outreach-src-"),
                  "responseMode": "onReceived", "options": {}},
                 (0, 300), ver=2.1, webhookId=str(base.uuid.uuid4()))

    build = code(w, "Build run", r"""
const b = $input.first().json.body || {};
const queries = (b.queries && b.queries.length ? b.queries : ['hotel', 'guest house']).map(String);
const input = {
  searchStringsArray: queries,
  locationQuery: (b.city || 'Lagos') + ', Nigeria',
  countryCode: 'ng',
  language: 'en',
  maxCrawledPlacesPerSearch: Math.min(Number(b.per_query) || 30, 500),
  website: 'withWebsite',                  // no website = no email and no leads, so skip them (and their cost)
  skipClosedPlaces: true,
  scrapeContacts: true,                    // emails + LinkedIn page from the hotel's website
  maximumLeadsEnrichmentRecords: Number(b.leads_per_place) || 0,   // named people with title, email, LinkedIn
  leadsEnrichmentDepartments: b.departments || ['c_suite', 'operations'],
  verifyLeadsEnrichmentEmails: Number(b.leads_per_place) > 0,
};
if (!input.maximumLeadsEnrichmentRecords) { delete input.leadsEnrichmentDepartments; delete input.verifyLeadsEnrichmentEmails; }
// Two guards: this pre-check refuses a run whose WORST case exceeds max_usd, and the run itself carries maxTotalChargeUsd.
// Prices per Apify's pay-per-event page: place $0.004 + website filter $0.001 + skip-closed $0.001 + contacts $0.002 on the
// FREE tier; each lead $0.10 on FREE ($0.005 on paid tiers: pass lead_usd to lower it once the account's tier is known).
const maxUsd = Number(b.max_usd) || 5;
const leadUsd = b.lead_usd != null ? Number(b.lead_usd) : 0.10;
const places = input.maxCrawledPlacesPerSearch * queries.length;
const worst = places * (0.008 + input.maximumLeadsEnrichmentRecords * leadUsd);
if (worst > maxUsd) throw new Error('Worst-case cost $' + worst.toFixed(2) + ' exceeds the cap $' + maxUsd.toFixed(2) + '; lower per_query / leads_per_place or raise max_usd');
return [{ json: { input, max_usd: maxUsd, worst_usd: worst, city: b.city || 'Lagos' } }];
""", (240, 300))

    start = apify_http(w, "Start Apify run", "POST",
                       "=https://api.apify.com/v2/acts/" + ACTOR + "/runs?maxTotalChargeUsd={{ $json.max_usd }}&timeout=1700",
                       (480, 300), cred, body="={{ JSON.stringify($json.input) }}")
    wait = w.add("Wait", "n8n-nodes-base.wait", {"resume": "timeInterval", "amount": 45, "unit": "seconds"},
                 (720, 300), ver=1.1, webhookId=str(base.uuid.uuid4()))
    check = apify_http(w, "Check run", "GET",
                       "=https://api.apify.com/v2/actor-runs/{{ $('Start Apify run').first().json.data.id }}", (960, 300), cred)
    done = if_node(w, "Succeeded?", "={{ $json.data.status }}", "string", "equals", (1200, 300), right="SUCCEEDED")
    running = if_node(w, "Still running?", "={{ ['READY','RUNNING'].includes($json.data.status) }}", "boolean", "true", (1200, 520))
    fail = w.add("Run failed", "n8n-nodes-base.stopAndError",
                 {"errorMessage": "={{ 'Apify run ' + $json.data.status + ' (' + $json.data.statusMessage + ')' }}"}, (1440, 600), ver=1)
    fetch = apify_http(w, "Fetch items", "GET",
                       "=https://api.apify.com/v2/datasets/{{ $json.data.defaultDatasetId }}/items?clean=true&limit=3000",
                       (1440, 200), cred)

    norm = code(w, "Normalise", r"""
const city = $('Build run').first().json.city;
const rows = $input.all().map(i => i.json);
const arr = v => Array.isArray(v) ? v : (v ? [v] : []);
const str = v => (v == null ? '' : String(v)).trim();
const EMAIL = /^[^\s@]+@[^\s@]+\.[a-z]{2,}$/i;
const JUNK = /(sentry|wixpress|example\.|domain\.com|yourdomain|your-?email|@2x|\.(png|jpe?g|webp|gif|svg)$|noreply|no-reply|godaddy|wordpress)/i;
const okEmail = e => EMAIL.test(e) && !JUNK.test(e);
const liUrl = v => { const s = str(typeof v === 'object' && v ? (v.url || v.linkedin || v.linkedinProfile) : v); return /linkedin\.com/i.test(s) ? s.split('?')[0] : ''; };
const places = [], leads = [], seenP = new Set(), seenL = new Set();
for (const r of rows) {
  const pid = str(r.placeId || r.cid || r.fid || r.url);
  if (!pid || seenP.has(pid)) continue;
  seenP.add(pid);
  const generic = [...new Set(arr(r.emails).map(str).filter(okEmail).map(e => e.toLowerCase()))];
  const companyLi = arr(r.linkedIns || r.linkedins || r.linkedin).map(liUrl).find(Boolean) || '';
  places.push({ place_id: pid, name: str(r.title), city: str(r.city) || city, address: str(r.address), website: str(r.website),
                phone: str(r.phone || r.phoneUnformatted), company_linkedin: companyLi, generic_emails: generic, raw: r });
  for (const e of generic) {
    const k = pid + '|' + e; if (seenL.has(k)) continue; seenL.add(k);
    leads.push({ place_id: pid, kind: 'generic', contact_email: e, email_status: 'unknown' });
  }
  for (const p of arr(r.leadsEnrichment)) {
    const email = str(p.email || p.workEmail || p.emailAddress).toLowerCase();
    if (!okEmail(email)) continue;
    const k = pid + '|' + email; if (seenL.has(k)) continue; seenL.add(k);
    const ev = p.emailVerification;
    const status = typeof ev === 'string' ? ev : str(ev && (ev.status || ev.result || ev.quality || ev.state)) || 'unknown';
    leads.push({ place_id: pid, kind: 'person',
                 contact_name: str(p.fullName || p.name || [p.firstName, p.lastName].filter(Boolean).join(' ')),
                 contact_title: str(p.jobTitle || p.title || p.position),
                 contact_email: email, email_status: status.toLowerCase(),
                 contact_linkedin: liUrl(p.linkedinProfile || p.linkedin || p.linkedinUrl || p.linkedIn),
                 department: str(p.departments && p.departments[0] || p.department) });
  }
}
return [{ json: { places, leads } }];
""", (1680, 200))

    save_p = w.add("Save places", "n8n-nodes-base.httpRequest", {
        "method": "POST", "url": SB + "/outreach_places?on_conflict=place_id",
        "authentication": "predefinedCredentialType", "nodeCredentialType": "supabaseApi",
        "sendHeaders": True, "headerParameters": {"parameters": [{"name": "Prefer", "value": "resolution=merge-duplicates,return=minimal"}]},
        "sendBody": True, "specifyBody": "json", "jsonBody": "={{ JSON.stringify($json.places) }}",
        "options": {"timeout": 60000}}, (1920, 200), ver=4.2, creds=base.C["sb"])
    save_l = w.add("Save leads", "n8n-nodes-base.httpRequest", {
        "method": "POST", "url": SB + "/outreach_leads?on_conflict=place_id,contact_email",
        "authentication": "predefinedCredentialType", "nodeCredentialType": "supabaseApi",
        "sendHeaders": True, "headerParameters": {"parameters": [{"name": "Prefer", "value": "resolution=ignore-duplicates,return=minimal"}]},
        "sendBody": True, "specifyBody": "json", "jsonBody": "={{ JSON.stringify($('Normalise').first().json.leads) }}",
        "options": {"timeout": 60000}}, (2160, 200), ver=4.2, creds=base.C["sb"])

    w.chain(hook, build, start, wait, check, done)
    w.link(done, fetch, 0)
    w.link(done, running, 1)
    w.link(running, wait, 0)
    w.link(running, fail, 1)
    w.chain(fetch, norm, save_p, save_l)
    n_first, _ = notify(w, "Sourcing report", r"""
const n = $('Normalise').first().json;
const persons = n.leads.filter(l => l.kind === 'person').length;
return '*Google Maps sourcing finished*\n' + n.places.length + ' hotels saved, ' + n.leads.length + ' email rows (' + persons + ' with a named person). Only named people get emailed.';
""", (2400, 200))
    w.link(save_l, n_first)
    return w


PARSE_PEOPLE_JS = r"""
// One item per Firecrawl LinkedIn search. Keep owners / MDs / CEOs / GMs of independent hotels, one best person per hotel.
const cap = $('Build searches').first().json.max_companies;
let credits = 0, profiles = 0, noCompany = 0, notHotel = 0, chain = 0, wrongRole = 0;
const str = v => (v == null ? '' : String(v)).trim();
const CITIES = ['Lagos','Abuja','Port Harcourt','Ibadan','Enugu','Kano','Benin','Warri','Uyo','Owerri','Calabar','Kaduna','Abeokuta','Asaba','Jos','Ilorin','Akure','Awka','Onitsha','Aba','Yenagoa','Maiduguri','Sokoto','Makurdi','Lokoja','Abakaliki','Umuahia','Ado Ekiti','Osogbo','Minna','Bauchi','Gombe','Yola','Katsina','Dutse','Lafia','Jalingo','Damaturu','Birnin Kebbi','Gusau'];
const HOTELISH = /(hotel|suites?|\binn\b|lodge|guest\s?house|resort|apartments?|residen(ce|ces|cy)|motel|villa|palace|towers?|gardens?|\bcourt\b|plaza|continental|lounge|inns|hostel|chalet|royale?|hospitality|grand|heights|crest|sanctuary|bnb|b&b)/i;
const CHAINS = /(radisson|marriott|hilton|sheraton|\bibis\b|accor|hyatt|best western|\bbwc\b|ihg|intercontinental|four points|m[oö]venpick|wyndham|protea|golden tulip|transcorp|eko hotel|federal palace|southern sun|kempinski|sofitel|novotel|holiday inn|crowne plaza|le meridien|\bbon hotel|\bnordic\b|louvre|\bcitiq\b|la maison|oriental hotel|lagos continental)/i;
const RANK = [[1, /(owner|co-?owner|founder|co-?founder|proprietor|chairman|proprietress)/i], [2, /(\bceo\b|chief executive|managing director|\bm\.?d\b|president|managing partner)/i], [3, /(general manager|\bgm\b|\bdirector\b|hotel manager|executive director)/i]];
const rankOf = r => { if (/(assistant|deputy|asst|junior|trainee|former|\bex-|regional|front office|operations manager)/i.test(r)) return 0; for (const [n, re] of RANK) if (re.test(r)) return n; return 0; };
const normKey = c => c.toLowerCase().replace(/\b(ltd|limited|nigeria|nig|plc|and|the|co|company|group|services?|ventures?|enterprises?|investments?)\b/g, '').replace(/[^a-z0-9]/g, '');
const titleCase = s => s.replace(/\w\S*/g, w => w[0].toUpperCase() + w.slice(1).toLowerCase());
const cleanName = s => {
  let n = s.replace(/[\u{1F000}-\u{1FFFF}\u{2600}-\u{27BF}]/gu, '').replace(/\b(MIH|FIH|MBA|PhD|FCA|ACA|Dr\.?|Chief|Engr\.?|Mrs?\.?|Prince|Elder|Alhaji|Barr\.?)\b/gi, ' ').replace(/[,|(].*$/, '').replace(/\s+/g, ' ').trim();
  if (n === n.toUpperCase() || n === n.toLowerCase()) n = titleCase(n);
  return n;
};
const byCompany = new Map();
for (const it of $input.all()) {
  const d = it.json || {};
  credits += Number(d.creditsUsed) || 0;
  const web = (d.data && d.data.web) || (Array.isArray(d.data) ? d.data : []);
  for (const r of web) {
    const url = str(r.url).split('?')[0];
    if (!/linkedin\.com\/in\//i.test(url)) continue;
    profiles++;
    const title = str(r.title).replace(/\s*[-|–]\s*LinkedIn.*$/i, '').trim();
    const desc = str(r.description);
    const parts = title.split(/\s+[-–|]\s+/);
    const name = cleanName(parts[0] || '');
    const rest = parts.slice(1).join(' - ');
    let role = '', company = '';
    const ROLE_RE = /(?:group\s+|hotel\s+)?(?:ceo|chief executive officer)|chairman|managing director|\bmd\b|co-?owner|owner|co-?founder|founder|proprietor|general manager|executive director|director|president/i.source;
    let m = rest.match(/^(.*?)\s+(?:at|@)\s+(.+)$/i);
    if (m) { role = m[1]; company = m[2]; }
    else if ((m = rest.match(new RegExp('^(' + ROLE_RE + ')(?:\\s*,\\s*|\\s*:\\s*|\\s+of\\s+|\\s+)(.+)$', 'i')))) { role = m[1]; company = m[2]; }
    else if ((m = desc.match(new RegExp('(' + ROLE_RE + ')\\.\\s+([^.]{3,70})\\.\\s+\\w{3}\\s+\\d{4}\\s*-\\s*Present', 'i')))) { role = m[1]; company = m[2]; }
    else {
      role = rest;
      const ex = desc.match(/(?:Experience|Company):\s*([^·|.]{3,70})/i) || desc.match(/\b(?:at|@)\s+([A-Z][^.·|,]{3,60})/);
      if (ex) company = ex[1];
    }
    company = company.replace(/\s*[-|].*$/, '').replace(/[.…]+$/, '').replace(/\s+(and|&)\s*$/i, '').trim();
    if (!name || !company) { noCompany++; continue; }
    if (CHAINS.test(company)) { chain++; continue; }
    if (!HOTELISH.test(company)) { notHotel++; continue; }
    const rank = rankOf(role + ' ' + title);
    if (!rank) { wrongRole++; continue; }
    const city = CITIES.find(c => new RegExp('\\b' + c + '\\b', 'i').test(title + ' ' + desc)) || '';
    const key = normKey(company);
    if (!key) continue;
    const person = { name, first_name: name.split(' ')[0], title: role || title, url: url.replace(/^https?:\/\/[a-z]{2,3}\.linkedin/i, 'https://www.linkedin'), rank };
    const cur = byCompany.get(key);
    if (!cur || rank < cur.person.rank) byCompany.set(key, { key, company, city: city || (cur && cur.city) || '', person });
  }
}
const all = [...byCompany.values()].sort((a, b) => a.person.rank - b.person.rank).slice(0, cap);
if (!all.length) return [{ json: { _empty: true, stats: { searches: $input.all().length, profiles, noCompany, notHotel, chain, wrongRole, credits } } }];
return all.map((c, i) => ({ json: { ...c, stats: i === 0 ? { searches: $input.all().length, profiles, noCompany, notHotel, chain, wrongRole, companies: all.length, credits } : undefined } }));
"""

PICK_SITE_AND_EMAILS_JS = r"""
// Per hotel: pick the official website from the Firecrawl results, fetch it (free, from n8n) and choose the best inbox.
const companies = $('Parse people').all().map(i => i.json);
const results = $input.all().map(i => i.json);
const str = v => (v == null ? '' : String(v)).trim();
const AGG = /(linkedin|facebook|instagram|twitter|x\.com|youtube|tiktok|booking\.com|tripadvisor|expedia|agoda|hotels\.ng|trivago|wikipedia|wikidata|hotels\.com|kayak|airbnb|hostelworld|zoominfo|rocketreach|crunchbase|yelp|google|jumia|nairaland|mapcarta|apollo\.io|dnb\.com|opencorporates|cybo|businesslist|nigeriagalleria|vconnect|ngcareers|jobberman|pinterest|medium\.com|wordpress\.com|blogspot|wixsite|linktr\.ee|ng\.linkedin|bestpricecomparision|hotelscombined|momondo|skyscanner|priceline|orbitz|travelocity|hoteltonight|lasgidi|nigeriatravel|roomsfinder|infoguidenigeria|yellowpages|ng\.kompass|kompass|afrikanet|tourism)/i;
const FREE = /^(gmail|yahoo|ymail|outlook|hotmail|live|icloud|proton|protonmail|aol|rocketmail)\.[a-z.]+$/i;
const JUNK = /(sentry|wixpress|example\.|domain\.com|yourdomain|your-?email|@2x|\.(png|jpe?g|webp|gif|svg|css|js)$|noreply|no-reply|donotreply|godaddy|wordpress|privacy|abuse|webmaster|postmaster|unsubscribe|email\.com$|test@|name@|user@|john@|jane@|@sentry|schema\.org|w3\.org)/i;
const EMAIL = /[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/g;
const ROLE_WORDS = '(info|reservations?|booking|bookings|reception|enquir(?:y|ies)|contact|sales|hello|stay|frontdesk|front\\.desk|admin|manager|gm|md|ceo|spa|events|marketing|support|care|service|guest|concierge|stays|book)';
const tokens = s => s.toLowerCase().replace(/\b(hotel|hotels|suites?|and|the|ltd|limited|nigeria|lagos|abuja|guest|house|resort|inn|lodge|apartments?)\b/g, ' ').split(/[^a-z0-9]+/).filter(t => t.length >= 4);
// n8n's Code sandbox may not expose URL, so parse by hand.
const parseUrl = u => { const m = str(u).match(/^(https?):\/\/([^\/?#:]+)/i); return m ? { origin: m[1].toLowerCase() + '://' + m[2].toLowerCase(), host: m[2].toLowerCase().replace(/^www\./, '') } : null; };
const regDomain = h => { const p = h.split('.'); return (p.length >= 3 && /^(com|co|org|net|gov|edu|ac)$/.test(p[p.length - 2]) && p[p.length - 1].length === 2) ? p.slice(-3).join('.') : p.slice(-2).join('.'); };
const absUrl = (p, origin) => /^https?:/i.test(p) ? p : (p.startsWith('//') ? 'https:' + p : origin + (p.startsWith('/') ? '' : '/') + p);
// The hotel's name must appear in the registrable domain itself (capitalhotelsng.org), not just the page title or a subdomain,
// otherwise booking sites and directories that mention the hotel get picked.
const pickSite = (c, res) => {
  const web = (res && res.data && res.data.web) || [];
  const toks = tokens(c.company);
  if (!toks.length) return null;
  for (const r of web) {
    const u = parseUrl(r.url);
    if (!u || AGG.test(u.host)) continue;
    const label = regDomain(u.host).split('.')[0];
    if (!toks.some(t => label.includes(t))) continue;
    return u;
  }
  return null;
};
const cleanEmail = e => {
  e = e.toLowerCase().replace(/^[^a-z]+(?=(?:[a-z]*))/, m => m);
  const m = e.match(new RegExp('^\\d{2,}(' + ROLE_WORDS + '[a-z0-9._-]*@.+)$'));
  if (m) e = m[1];
  return e.replace(/^[.\-_]+/, '');
};
const fetchText = async (url, timeout = 15000) => {
  try {
    return String(await this.helpers.httpRequest({ url, method: 'GET', timeout, ignoreHttpStatusCodes: true, skipSslCertificateValidation: true,
      headers: { 'User-Agent': 'AlejoBot/1.0 (+https://alejo-nine.vercel.app)', 'Accept': 'text/html' } }));
  } catch (e) { return ''; }
};
// Most small hotels' official sites never show up in search (booking sites outrank them), so guess the domain from the name
// (capital hotels -> capitalhotelsng.org) and keep a guess only if the page really is that hotel's.
const STOPW = /^(ltd|limited|plc|nigeria|nig|the|and|of|co|company|services|group|ventures|enterprises|investments)$/;
const CITYW = /^(lagos|abuja|ibadan|kano|enugu|owerri|calabar|uyo|kaduna|warri|benin|asaba|jos|ilorin|port|harcourt|abeokuta|akure|awka|onitsha|aba)$/;
const HOTELW = /^(hotel|hotels|suites?|inn|lodge|resort|resorts|guesthouse|guest|house|apartments?|residence|residences|motel)$/;
const guessSlugs = company => {
  const words = company.toLowerCase().replace(/&/g, ' and ').replace(/[^a-z0-9 ]/g, ' ').split(/\s+/).filter(w => w && !STOPW.test(w) && !CITYW.test(w));
  const core = words.filter(w => !HOTELW.test(w)).join('');
  if (core.length < 4) return [];
  return [...new Set([words.join(''), core + 'hotel', core + 'hotels', core + 'hotelsng', core + 'ng', core + 'suites'])].filter(s => s.length >= 4 && s.length <= 40);
};
const verifySite = (html, toks) => {
  const t = html.slice(0, 200000).toLowerCase();
  if (t.length < 300) return false;
  if (/(domain (is )?for sale|buy this domain|may be for sale|hugedomains|sedo\.com|parked free|account suspended|this site can.t be reached)/.test(t.slice(0, 8000))) return false;
  // Every distinctive word of the name, a hotel word, and evidence that it is the NIGERIAN property (a generic name like "Oasis Hotel"
  // otherwise matches hotels anywhere in the world).
  return toks.every(x => t.includes(x)) && /(hotel|suites|rooms|guest ?house|accommodation|booking|reservation|\bstay\b)/.test(t)
    && /(nigeria|\+ ?234|\(?234\)?[ -]?[789]\d|\b0[789][01]\d[ -]?\d{3}[ -]?\d{4}|₦|naira)/.test(t);
};
const guessSite = async (c) => {
  const toks = tokens(c.company);
  if (!toks.length) return null;
  const cands = [];
  for (const slug of guessSlugs(c.company)) for (const tld of ['.com.ng', '.ng', '.com', '.org']) cands.push(slug + tld);
  for (let i = 0; i < cands.length; i += 8) {
    const batch = cands.slice(i, i + 8);
    const pages = await Promise.all(batch.map(d => fetchText('https://' + d + '/', 7000)));
    for (let k = 0; k < batch.length; k++) if (verifySite(pages[k], toks)) return { origin: 'https://' + batch[k], host: batch[k] };
  }
  return null;
};
const emailsIn = html => {
  const t = html.replace(/\s*\[\s*at\s*\]\s*|\s*\(\s*at\s*\)\s*/gi, '@').replace(/\s*\[\s*dot\s*\]\s*|\s*\(\s*dot\s*\)\s*/gi, '.').replace(/&#64;|&commat;|%40/gi, '@');
  const found = (t.match(EMAIL) || []).map(cleanEmail).filter(e => !JUNK.test(e) && /^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$/.test(e));
  return [...new Set(found)];
};
const work = async (c, res) => {
  const site = pickSite(c, res) || await guessSite(c);
  const out = { ...c, website: site ? site.origin : '', domain: site ? site.host : '', emails: [], best_email: '', best_reason: '' };
  if (!site) return out;
  let html = await fetchText(site.origin + '/');
  let emails = emailsIn(html);
  if (!emails.length) {
    const links = [...html.matchAll(/href=["']([^"'#]*contact[^"'#]*)["']/gi)].map(m => m[1]).slice(0, 2);
    const paths = links.length ? links : ['/contact', '/contact-us'];
    for (const p of paths) {
      emails = emailsIn(await fetchText(absUrl(p, site.origin)));
      if (emails.length) break;
    }
  }
  out.emails = emails.slice(0, 8);
  const pfn = c.person.first_name.toLowerCase().replace(/[^a-z]/g, '');
  const pln = c.person.name.split(' ').slice(-1)[0].toLowerCase().replace(/[^a-z]/g, '');
  let best = null;
  for (const e of out.emails) {
    const [local, dom] = e.split('@');
    let s = 0, why = 'hotel inbox';
    if ((pfn.length >= 3 && local.includes(pfn)) || (pln.length >= 4 && local.includes(pln))) { s += 10; why = 'matches owner name'; }
    if (regDomain(dom) === regDomain(site.host)) s += 3; else if (FREE.test(dom)) s += 1; else s -= 2;
    if (/^(reservations?|bookings?|book|stay|stays)$/.test(local)) s += 3;
    else if (/^(info|contact|hello|enquir(?:y|ies)|reception|frontdesk|manager|gm|md|ceo|sales)$/.test(local)) s += 2;
    if (/^(support|care|hr|careers?|jobs?|press|media|spa|events|marketing|admin)$/.test(local)) s -= 1;
    if (!best || s > best.s) best = { e, s, why };
  }
  if (best) { out.best_email = best.e; out.best_reason = best.why; }
  return out;
};
const rows = [];
for (let i = 0; i < companies.length; i += 5) {
  const chunk = companies.slice(i, i + 5);
  rows.push(...await Promise.all(chunk.map((c, j) => work(c, results[i + j]))));
}
const searchCredits = results.reduce((a, r) => a + (Number(r && r.creditsUsed) || 0), 0);
const stats0 = companies[0] && companies[0].stats || {};
const places = [], leads = [], seen = new Set();
const CAMPAIGN = $('Build searches').first().json.campaign || 'main', STATUS = $('Build searches').first().json.status || 'new';
for (const r of rows) {
  if (!r.domain) continue;
  const pid = 'web:' + r.domain;
  places.push({ place_id: pid, name: r.company, city: r.city, website: r.website, generic_emails: r.emails,
                raw: { source: 'firecrawl-people', person: r.person, best_reason: r.best_reason } });
  if (r.best_email && !seen.has(pid + r.best_email)) {
    seen.add(pid + r.best_email);
    leads.push({ place_id: pid, kind: 'person', contact_name: r.person.name, contact_title: r.person.title, contact_email: r.best_email,
                 email_status: 'unknown', contact_linkedin: r.person.url, notes: r.best_reason, campaign: CAMPAIGN, status: STATUS });
  }
}
return [{ json: { places, leads, stats: { ...stats0, site_search_credits: searchCredits, hotels_with_site: places.length,
  leads_ready: leads.length, owner_name_emails: leads.filter(l => l.notes === 'matches owner name').length,
  sample: rows.slice(0, 6).map(r => ({ company: r.company, person: r.person.name, site: r.website, email: r.best_email })) } } }];
"""


def people_to_leads():
    """LinkedIn owners/MDs (Firecrawl search) -> hotel website (Firecrawl search) -> best inbox (fetched free by n8n) -> Supabase."""
    fc = header_credential("Alejo Outreach - Firecrawl key", "FIRECRAWL_API_KEY")
    w = WF("Alejo Outreach - People to Leads")
    hook = w.add("Webhook", "n8n-nodes-base.webhook",
                 {"httpMethod": "POST", "path": path_secret("OUTREACH_PEOPLE_PATH", "alejo-outreach-ppl-"),
                  "responseMode": "onReceived", "options": {}}, (0, 300), ver=2.1, webhookId=str(base.uuid.uuid4()))
    build = code(w, "Build searches", r"""
const b = $input.first().json.body || {};
const limit = Math.min(Number(b.limit) || 20, 50);
let queries = Array.isArray(b.queries) ? b.queries.map(String) : [];
if (!queries.length) {
  const cities = b.cities || ['Lagos','Abuja','Port Harcourt','Ibadan','Enugu','Kano','Benin City','Warri','Uyo','Owerri','Calabar','Kaduna'];
  const kinds = b.kinds || ['hotel','hotel and suites','guest house','resort'];
  for (const c of cities) for (const k of kinds)
    queries.push('site:linkedin.com/in (owner OR founder OR CEO OR "managing director" OR "general manager") "' + k + '" ' + c + ' Nigeria');
}
const start = Number(b.offset) || 0, n = Number(b.max_searches) || queries.length;
const picked = queries.slice(start, start + n);
const maxCompanies = Number(b.max_companies) || 200;
const maxCredits = Number(b.max_credits) || 100;
// Firecrawl search = 2 credits per 10 results. Refuse a run whose worst case is over the cap.
// site_search (default off) also pays 2 credits per hotel to look its website up; otherwise n8n guesses the domain for free.
const siteSearch = !!b.site_search;
const worst = picked.length * Math.ceil(limit / 10) * 2 + (siteSearch ? maxCompanies * 2 : 0);
if (worst > maxCredits) throw new Error('Worst-case ' + worst + ' Firecrawl credits exceeds max_credits ' + maxCredits + '; lower max_searches / limit / max_companies or raise max_credits');
// campaign / status: leads are saved into this campaign. Anything other than 'main' should be saved as 'queued' so nothing is emailed before review.
const campaign = String(b.campaign || 'main').replace(/[^a-z0-9_-]/gi, '').toLowerCase() || 'main';
const status = ['new', 'queued'].includes(b.status) ? b.status : 'new';
return picked.map(q => ({ json: { query: q, limit, max_companies: maxCompanies, site_search: siteSearch, campaign, status } }));
""", (240, 300))
    search1 = w.add("Search LinkedIn people", "n8n-nodes-base.httpRequest", {
        "method": "POST", "url": "https://api.firecrawl.dev/v2/search", "authentication": "genericCredentialType",
        "genericAuthType": "httpHeaderAuth", "sendBody": True, "specifyBody": "json",
        "jsonBody": "={{ JSON.stringify({ query: $json.query, limit: $json.limit, sources: ['web'] }) }}",
        "options": {"timeout": 90000, "batching": {"batch": {"batchSize": 1, "batchInterval": 2500}}}},
        (480, 300), ver=4.2, creds=fc, onError="continueRegularOutput", retryOnFail=True, maxTries=3, waitBetweenTries=6000)
    parse = code(w, "Parse people", PARSE_PEOPLE_JS, (720, 300))
    empty = if_node(w, "Any hotels?", "={{ !$json._empty }}", "boolean", "true", (960, 300))
    search2 = w.add("Search hotel website", "n8n-nodes-base.httpRequest", {
        "method": "POST", "url": "https://api.firecrawl.dev/v2/search", "authentication": "genericCredentialType",
        "genericAuthType": "httpHeaderAuth", "sendBody": True, "specifyBody": "json",
        "jsonBody": "={{ JSON.stringify({ query: '\"' + $json.company + '\" ' + ($json.city || 'Nigeria') + ' hotel official website', limit: 5, sources: ['web'] }) }}",
        "options": {"timeout": 90000, "batching": {"batch": {"batchSize": 1, "batchInterval": 2500}}}},
        (1200, 300), ver=4.2, creds=fc, onError="continueRegularOutput", retryOnFail=True, maxTries=3, waitBetweenTries=6000)
    emails = code(w, "Pick website and emails", PICK_SITE_AND_EMAILS_JS, (1440, 300))
    save_p = w.add("Save places", "n8n-nodes-base.httpRequest", {
        "method": "POST", "url": SB + "/outreach_places?on_conflict=place_id",
        "authentication": "predefinedCredentialType", "nodeCredentialType": "supabaseApi",
        "sendHeaders": True, "headerParameters": {"parameters": [{"name": "Prefer", "value": "resolution=merge-duplicates,return=minimal"}]},
        "sendBody": True, "specifyBody": "json", "jsonBody": "={{ JSON.stringify($json.places) }}",
        "options": {"timeout": 60000}}, (1680, 300), ver=4.2, creds=base.C["sb"])
    save_l = w.add("Save leads", "n8n-nodes-base.httpRequest", {
        "method": "POST", "url": SB + "/outreach_leads?on_conflict=place_id,contact_email",
        "authentication": "predefinedCredentialType", "nodeCredentialType": "supabaseApi",
        "sendHeaders": True, "headerParameters": {"parameters": [{"name": "Prefer", "value": "resolution=ignore-duplicates,return=minimal"}]},
        "sendBody": True, "specifyBody": "json", "jsonBody": "={{ JSON.stringify($('Pick website and emails').first().json.leads) }}",
        "options": {"timeout": 60000}}, (1920, 300), ver=4.2, creds=base.C["sb"])
    use_search = if_node(w, "Search for sites?", "={{ $('Build searches').first().json.site_search }}", "boolean", "true", (1080, 300))
    w.chain(hook, build, search1, parse, empty)
    w.link(empty, use_search, 0)
    w.link(use_search, search2, 0)       # paid: Firecrawl looks the hotel's website up
    w.link(use_search, emails, 1)        # default: n8n guesses the domain for free
    w.chain(search2, emails, save_p, save_l)
    # Slack report, including how many Firecrawl credits are left (the balance has dropped unexpectedly before)
    left = w.add("Firecrawl credits left", "n8n-nodes-base.httpRequest", {
        "method": "GET", "url": "https://api.firecrawl.dev/v2/team/credit-usage", "authentication": "genericCredentialType",
        "genericAuthType": "httpHeaderAuth", "options": {"timeout": 30000}}, (2160, 300), ver=4.2, creds=fc,
        onError="continueRegularOutput", alwaysOutputData=True)
    r_first, _ = notify(w, "Sourcing report", r"""
const s = $('Pick website and emails').first().json.stats;
const fc = $input.first().json || {};
const left = fc.data && fc.data.remainingCredits != null ? fc.data.remainingCredits : null;
const used = (s.credits || 0) + (s.site_search_credits || 0);
let t = '*Lead sourcing finished*\n' + s.profiles + ' LinkedIn profiles -> ' + s.companies + ' independent hotels -> ' + s.hotels_with_site + ' websites found -> *' + s.leads_ready + ' ready leads* added.\nFirecrawl credits used: ' + used + (left != null ? ' | left: ' + left : '');
if (left != null && left < 50) t += '\n:warning: Firecrawl credits are low (' + left + ' left).';
return t;
""", (2400, 300))
    w.link(save_l, left)
    w.link(left, r_first)
    none_first, _ = notify(w, "Nothing found", r"""
const s = ($input.first().json || {}).stats || {};
return '*Lead sourcing finished with nothing usable*\n' + (s.profiles || 0) + ' LinkedIn profiles searched, no independent hotels with a clear owner/manager. Firecrawl credits used: ' + (s.credits || 0) + '.';
""", (1200, 520))
    w.link(empty, none_first, 1)
    return w


# ============================================================ sending
DEMO_URL = "https://alejo-nine.vercel.app/#demo"

CONFIG_JS = r"""
// EDIT THESE before the first real send. The workflow refuses to send while a TODO is left.
const LIVE = false;                                  // false = scheduled runs only PREVIEW emails; true = scheduled runs really send
const SENDER_NAME = 'TODO your name';
const ADDRESS = 'TODO business name and postal address';     // required in a commercial email (CAN-SPAM, NDPA good practice)
const DAILY_CAP = 30;                                // emails per day across all runs; raise slowly (warm-up: 15, 20, 30, 40)
const PER_RUN = 3;                                   // emails per 20-minute run

const first = $input.first().json;
const fromWebhook = !!first.headers;
const b = first.body || {};
let mode = LIVE ? 'live' : 'dry';
if (fromWebhook) mode = ['dry', 'test'].includes(b.mode) ? b.mode : 'dry';      // the webhook can never trigger a real send
const perRun = fromWebhook && b.per_run ? Math.min(Number(b.per_run) || PER_RUN, 20) : PER_RUN;
if (mode !== 'dry' && (/TODO/.test(SENDER_NAME) || /TODO/.test(ADDRESS))) throw new Error('Set SENDER_NAME and ADDRESS in the Config node before sending');
if (mode === 'test' && !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(String(b.test_to || ''))) throw new Error('test mode needs test_to (your own address)');
const lagos = new Date(Date.now() + 3600000);        // Lagos is UTC+1 all year
const startOfDay = new Date(Date.UTC(lagos.getUTCFullYear(), lagos.getUTCMonth(), lagos.getUTCDate()) - 3600000).toISOString();
return [{ json: { mode, perRun, dailyCap: mode === 'live' ? DAILY_CAP : 999, startOfDay, senderName: SENDER_NAME, address: ADDRESS,
                  testTo: String(b.test_to || ''), demoUrl: '__DEMO_URL__', unsubBase: '__UNSUB_URL__' } }];
"""

PLAN_JS = r"""
const cfg = $('Config').first().json;
const EXEC_CAP = 15;          // the executives campaign has its OWN daily allowance; it is not counted in DAILY_CAP (Config)
const today = $input.all().map(i => i.json).filter(j => j && j.id);
const sentExec = today.filter(j => j.campaign === 'executives').length;
const sentToday = today.length - sentExec;                        // everything except executives, counted against DAILY_CAP
const execCap = cfg.mode === 'live' ? EXEC_CAP : 999;
const nOther = Math.max(0, Math.min(cfg.perRun, cfg.dailyCap - sentToday));
const nExec = Math.max(0, Math.min(cfg.perRun, execCap - sentExec));
return [{ json: { n: nOther + nExec, nOther, nExec, sentToday, sentExec, execCap } }];
"""

COMPOSE_JS = r"""
// The 3-email sequence. Plain text, short, in the hotel's own terms; only claims about Alejo that are true today.
const cfg = $('Config').first().json;
// Two separate daily allowances: executives (EXEC_CAP) and everything else (DAILY_CAP). Fetch a wide list, then keep each group within its quota.
const plan = $('Plan batch').first().json;
let quotaExec = plan.nExec, quotaOther = plan.nOther;
// Campaign 'january' is held until this moment (08:00 Lagos, Tuesday 5 January 2027). Test and dry runs may preview it earlier.
const JANUARY_START = Date.parse('2027-01-05T07:00:00Z');
const leads = $input.all().map(i => i.json)
  .filter(l => !(l.campaign === 'january' && cfg.mode === 'live' && Date.now() < JANUARY_START))
  .filter(l => l.campaign === 'executives' ? quotaExec-- > 0 : quotaOther-- > 0);
const caps = s => s.toLowerCase().replace(/(^|[\s(\-])([a-z])/g, (m, a, c) => a + c.toUpperCase());
// LinkedIn company names arrive messy: "(Lagos,abuja & Ibadan)" tails, a cut-off "Port" (Port Harcourt), stray punctuation.
const hotelName = h => {
  let s = String(h || '').replace(/\([^)]*\)?/g, ' ').replace(/[|,;]+\s*$/g, '').replace(/\s+/g, ' ').trim()
    .replace(/\s+(ltd\.?|limited|plc)$/i, '').replace(/\s+(port|port harcourt|lagos|abuja|ibadan)$/i, '').trim();
  return (s === s.toUpperCase() || s === s.toLowerCase()) ? caps(s) : s;
};
const firstName = n => { const t = String(n || '').trim().split(/\s+/)[0] || ''; return t === t.toUpperCase() || t === t.toLowerCase() ? caps(t) : t; };
const hash = s => { let h = 0; for (const c of s) h = (h * 31 + c.charCodeAt(0)) >>> 0; return h; };
const poss = h => /s$/i.test(h) ? h + "'" : h + "'s";      // Presken Hotels' / GardenTop Hotel's

const SUBJECTS = [h => 'Who answers ' + poss(h) + ' guests at night?', h => 'A question about ' + poss(h) + ' front desk'];
// Version 2 (campaign 'december'): the December / IJGB angle. Channel-neutral on purpose: Telegram is live today, WhatsApp is not, so no channel is promised.
// Lagos date decides the December wording: before 1 Dec "almost here", during December "is here".
const inDec = new Date(Date.now() + 3600000).getUTCMonth() === 11;
const SUBJECTS2 = [h => 'December bookings at ' + h, h => 'Is ' + h + ' ready for the December rush?'];
// Version 3 (campaign 'executives'): owners / CEOs / GMs, revenue and control angle.
const SUBJECTS3 = [h => 'Guest messages that wait at ' + h, h => 'A question for whoever runs ' + h];

const body = (step, l, hotel, name, unsub) => {
  const noPerson = !String(l.contact_name || '').trim();
  const passOn = noPerson ? "I could not find a direct contact for " + hotel + ", so I am writing to this inbox. Please pass this to the owner or whoever looks after guest messages.\n\n"
    : l.notes === 'matches owner name' ? '' : "I found this address on your website, so if it should go to someone else, please pass it on.\n\n";
  const sign = '\n\n' + cfg.senderName + '\nAlejo, the AI front desk for Nigerian hotels\n' + cfg.address + '\n\nNot for you? Unsubscribe here and I will not email again: ' + unsub;
  if (l.campaign === 'executives') {
    // Written for the person who runs the hotel (owner, CEO / MD, GM). Channel-neutral; promises nothing that is not live today.
    const t = String(l.contact_title || '');
    const role = /(owner|founder|proprietor|chairman|proprietress)/i.test(t) ? 'owner' : /(ceo|chief executive)/i.test(t) ? 'CEO'
      : /(managing director|\bmd\b|president|managing partner)/i.test(t) ? 'managing director' : /(general manager|\bgm\b|hotel manager|manager)/i.test(t) ? 'general manager' : '';
    const asRole = role ? 'As the ' + role + ' of ' + hotel + ', you' : 'You';
    if (step === 0) return 'Hello ' + name + ',\n\n' + passOn +
      'Most hotels lose bookings the same quiet way: a guest messages at night, or while the desk is busy, the reply comes hours later, and by then they have booked somewhere else. ' + asRole + ' probably see the effect in your occupancy, but never the messages behind it.\n\n' +
      "I'm " + firstName(cfg.senderName) + ' from Alejo. Alejo is an AI front desk that answers those guest messages in seconds, at any hour, in English or Pidgin, using only ' + poss(hotel) + ' own facts: rates, check-in time, directions, Wi-Fi and generator hours. If it is not sure of an answer, it asks your team once and remembers it, so you stay in control of what guests are told.\n\n' +
      'Would 15 minutes be worth it to see how it would work for ' + hotel + '? You can also try the live demo first: ' + cfg.demoUrl + sign;
    if (step === 1) return 'Hello ' + name + ',\n\nA quick follow-up on my note about guest messages at ' + hotel + '.\n\n' +
      'Picture a guest messaging three hotels at 10pm: "Is there a room tonight, and how much?" The hotel that replies first, with a clear price and directions, usually gets the booking. Alejo is that first reply every time, and anything it is unsure of goes to your team instead of being guessed.\n\n' +
      'I can show you with ' + poss(hotel) + ' real details in 15 minutes. Is there a day this week that suits you?' + sign;
    return 'Hello ' + name + ',\n\nI will stop here so I do not clutter your inbox.\n\n' +
      'If unanswered guest messages ever become a concern at ' + hotel + ', reply "demo" and I will set up a walkthrough with your details. Either way, I wish ' + hotel + ' a busy season.' + sign;
  }
  if (l.campaign === 'january') {
    // Approved by the user 16 Dec 2026. Claims only what is live: the website chat (one hotel in Oyo State, not named without permission).
    const intro = noPerson ? "I could not find a direct contact, so please pass this to the owner or whoever looks after guest messages. I'm not making a booking." : "I'm not making a booking.";
    if (step === 0) return 'Hello ' + name + ',\n\n' + intro + '\n\n' +
      "I'm " + firstName(cfg.senderName) + " from Alejo. When a guest asks about a room at 11pm and hears nothing until morning, they often book somewhere else.\n\n" +
      'Alejo answers them in seconds, in English or Pidgin, using only ' + poss(hotel) + " own information, such as rates, check-in time and directions. It sits as a chat box on your website, and when it isn't sure of something, it asks your staff. A hotel in Oyo State already uses it on their website.\n\n" +
      'Would you like a 15-minute demo with ' + poss(hotel) + ' own details? You can also try it here first: ' + cfg.demoUrl + sign;
    if (step === 1) return 'Hello ' + name + ',\n\nA quick example of what I meant. A guest writes late at night: "Do you have a room tomorrow, and is there light all night?"\n\n' +
      "Alejo replies at once from your own information. If it doesn't know the answer, it asks your staff, and it remembers their reply for the next guest.\n\n" +
      'Is there a day this week when I can show you? A phone number is enough to arrange it.' + sign;
    return 'Hello ' + name + ",\n\nThis is my last note, so I don't fill your inbox.\n\n" +
      'If slow replies to guests become a problem at ' + hotel + ', reply "demo" and I will set one up. I wish you a good year.' + sign;
  }
  if (l.campaign === 'december') {
    if (step === 0) return 'Hello ' + name + ',\n\n' + passOn +
      (inDec ? 'December is here, and a lot of IJGBs (Nigerians coming home from abroad) are looking for somewhere to stay.' : 'December is almost here, and a lot of IJGBs (Nigerians coming home from abroad) will be looking for somewhere to stay.') + ' Guests who are choosing between several hotels tend to book with the one that answers first, and a late reply, at night or when your team is busy at the desk, is a booking that goes to the next hotel.\n\n' +
      "I'm " + firstName(cfg.senderName) + ' from Alejo, and I can help ' + hotel + ' capture more of that revenue. Alejo answers guest messages in seconds, at any hour, in English or Pidgin, using only ' + poss(hotel) + ' own facts: rates, check-in time, directions, Wi-Fi and generator hours. If it is not sure of an answer, it asks your team once and remembers it.\n\n' +
      'Would 15 minutes be worth it to see how it would work for ' + hotel + (inDec ? ' during the December rush?' : ' before the December rush?') + ' You can also try the live demo first: ' + cfg.demoUrl + sign;
    if (step === 1) return 'Hello ' + name + ',\n\nA quick follow-up on my note about December at ' + hotel + '.\n\n' +
      'Picture an IJGB landing in Nigeria at 10pm and messaging three hotels: "Do you have a room tonight, and how much?" The hotel that replies in seconds, with a clear price and directions, tends to get the booking. Alejo does that automatically and passes anything it is unsure about to your team.\n\n' +
      (inDec ? 'Setting it up now means it is ready for the busiest weeks of the season. ' : 'Setting it up before the rush means it is ready when the messages start coming in. ') + 'I can show you with ' + poss(hotel) + ' real details in 15 minutes. Is there a day this week that suits you?' + sign;
    return 'Hello ' + name + ',\n\nI will stop here so I do not clutter your inbox.\n\n' +
      'If the December rush starts and guest messages begin to pile up at ' + hotel + ', reply "demo" and I will set up a walkthrough with your details. Either way, I wish ' + hotel + ' a very busy December.' + sign;
  }
  if (step === 0) return 'Hello ' + name + ',\n\n' + passOn +
    "I'm " + firstName(cfg.senderName) + ' from Alejo. We built an AI front desk for Nigerian hotels. It answers guests on Telegram, in English or Pidgin, using only ' + poss(hotel) + ' own facts: room rates, check-in time, Wi-Fi, directions, generator hours. If it is not sure of an answer, it asks your staff once from a live dashboard, and the answer is saved so guests get it instantly from then on.\n\n' +
    'It also takes booking requests, sends the day-before check-in reminder, and thanks guests after checkout. A message that waits until morning can be a booking that goes elsewhere, and a small team cannot reply to everyone at 2am.\n\n' +
    'Would 15 minutes be worth it to see it answering with ' + poss(hotel) + ' details? You can also try the live demo first: ' + cfg.demoUrl + sign;
  if (step === 1) return 'Hello ' + name + ',\n\nA quick follow-up on my note about ' + hotel + '.\n\n' +
    'Here is what it looks like in practice. A guest writes at 11pm: "Is breakfast included, and is there power at night?" Alejo answers in a few seconds, in the same language the guest used, from your own facts. If the question is new, your team gets it on Telegram, replies once, and that reply becomes the answer for every guest after.\n\n' +
    'I can show you this with ' + poss(hotel) + ' real details in 15 minutes. Is there a day this week that suits you?' + sign;
  return 'Hello ' + name + ',\n\nI will stop here so I do not clutter your inbox.\n\n' +
    'If answering guest messages ever becomes a headache at ' + hotel + ', reply "demo" and I will set up a walkthrough with your details. Either way, I wish ' + hotel + ' a busy season.' + sign;
};

const out = [];
for (const l of leads) {
  // Sheet-imported leads (campaign 'oyo') have no person: greet the hotel's team and ask the inbox to pass it on.
  const hotel = hotelName(l.hotel_name);
  const name = String(l.contact_name || '').trim() ? firstName(l.contact_name) : (hotel ? hotel + ' team' : '');
  if (!name || !hotel) continue;
  const unsub = cfg.unsubBase + '?t=' + l.unsubscribe_token;
  const subs = l.campaign === 'january' ? [h => 'Who answers ' + poss(h) + ' guests at night?'] : l.campaign === 'executives' ? SUBJECTS3 : l.campaign === 'december' ? SUBJECTS2 : SUBJECTS;
  const subject0 = subs[hash(l.contact_email) % subs.length](hotel);
  out.push({ json: { ...l, mode: cfg.mode, senderName: cfg.senderName, hotel, first_name: name,
    to: cfg.mode === 'test' ? cfg.testTo : l.contact_email, real_to: l.contact_email,
    subject: l.step === 0 ? subject0 : 'Re: ' + subject0,
    body: body(l.step, l, hotel, name, unsub) } });
}
return out;
"""

BUILD_UPDATE_JS = r"""
const lead = $('Loop Over Items').item.json;
const sent = $json || {};
const next = lead.step + 1;
const days = lead.step === 0 ? 3 : 5;                       // email 2 three days after email 1, email 3 five days after email 2
const nextAt = next >= 3 ? null : new Date(Date.now() + days * 86400000 + Math.floor(Math.random() * 4 * 3600000)).toISOString();
return { json: { id: lead.id, patch: { status: 'sent', step: next, last_sent_at: new Date().toISOString(), next_send_at: nextAt,
  gmail_thread_id: sent.threadId || lead.gmail_thread_id || '', gmail_message_id: sent.id || lead.gmail_message_id || '' } } };
"""

CLASSIFY_JS = r"""
// A new message in the inbox -> bounce / opt-out / auto-reply (ignore) / real reply.
const j = $json;
const addr = x => { const s = typeof x === 'string' ? x : JSON.stringify(x || ''); const m = s.match(/[\w.+-]+@[\w-]+(?:\.[\w-]+)+/i); return m ? m[0].toLowerCase() : ''; };
const from = addr(j.From || j.from);
const subject = String(j.Subject || j.subject || '');
const text = String(j.snippet || j.text || j.textPlain || j.textAsHtml || '').replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 500);
let kind = 'reply';
// n8n's Gmail "reply" also puts our own address in To, so a copy of every follow-up we send lands in the inbox with the SENT label.
const sentByUs = /"SENT"/.test(JSON.stringify(j.labels || j.labelIds || []));
if (sentByUs) kind = 'self';
else if (/(mailer-daemon|postmaster|mail delivery subsystem)/i.test(from + ' ' + JSON.stringify(j.From || '')) || /(delivery status notification|undeliverable|returned mail|failure notice|delivery has failed)/i.test(subject)) kind = 'bounce';
else if (/(out of office|automatic reply|auto-?reply|autoreply|on vacation|away from)/i.test(subject + ' ' + text.slice(0, 120))) kind = 'auto';
else if (/(^|\W)(unsubscribe|remove me|stop emailing|stop sending|do not contact|not interested|no thanks|no thank you)(\W|$)/i.test(text.slice(0, 200))) kind = 'optout';
return { json: { threadId: j.threadId || '', from, subject, text, kind } };
"""

DECIDE_JS = r"""
// Check the lead FIRST. For a message that is not one of our threads the lookup returns an empty item with no pairing information, and
// $('Classify').item then throws "Multiple matches", which failed the whole run (and any real reply later in the same batch).
const lead = Array.isArray($json) ? $json[0] : $json;
if (!lead || !lead.id) return { json: { skip: true } };
const c = $('Classify').item.json;
if (c.kind === 'auto' || c.kind === 'self') return { json: { skip: true } };
lead.contact_name = lead.contact_name || lead.contact_email;      // sheet-imported leads have no person's name
const status = c.kind === 'bounce' ? 'bounced' : c.kind === 'optout' ? 'opted_out' : 'replied';
return { json: { skip: false, id: lead.id, email: String(lead.contact_email || '').toLowerCase(), status, kind: c.kind,
  suppress: status !== 'replied',
  notify: status !== 'bounced',
  text: (status === 'replied' ? 'Reply to your Alejo outreach\n' : 'Opt-out from your Alejo outreach\n') + lead.contact_name + ' <' + c.from + '>\n"' + c.text.slice(0, 300) + '"\n\nOpen Gmail and reply from the same inbox.',
  slack: status === 'replied' ? '*Reply received* from ' + lead.contact_name + ' <' + c.from + '>\n> ' + c.text.slice(0, 280) + '\nOpen Gmail and answer from the same inbox.'
       : status === 'opted_out' ? '*Opt-out by reply* from ' + lead.contact_name + ' <' + c.from + '>\n> ' + c.text.slice(0, 200) + '\nSequence stopped; added to the suppression list.'
       : '*Bounce*: ' + lead.contact_email + ' could not be delivered. Sequence stopped; added to the suppression list.' } };
"""


class SendWF(WF):
    def body(self):
        b = super().body()
        b["settings"]["timezone"] = "Africa/Lagos"
        return b


def sender(stub_path=None):
    """The real Sender. With stub_path (used only by .tmp/sender_flow_test.py) it builds a throwaway copy whose Gmail nodes are stubs
    and whose webhook may also run 'live', so the whole flow, including the database update after a send, can be tested without Gmail."""
    w = SendWF("TEMP Sender flow test" if stub_path else "Alejo Outreach - Sender")
    unsub = ENV["N8N_BASE_URL"] + "/webhook/" + path_secret("OUTREACH_UNSUB_PATH", "alejo-unsubscribe-")
    sched = w.add("Every 20 min, weekdays 8-4", "n8n-nodes-base.scheduleTrigger",
                  {"rule": {"interval": [{"field": "cronExpression", "expression": "*/20 8-15 * * 1-5"}]}}, (0, 200), ver=1.2)
    hook = w.add("Preview or test webhook", "n8n-nodes-base.webhook",
                 {"httpMethod": "POST", "path": stub_path or path_secret("OUTREACH_SEND_PATH", "alejo-outreach-send-"),
                  "responseMode": "onReceived", "options": {}}, (0, 400), ver=2.1, webhookId=str(base.uuid.uuid4()))
    cfg_js = CONFIG_JS.replace("__DEMO_URL__", DEMO_URL).replace("__UNSUB_URL__", unsub)
    if stub_path:
        cfg_js = (cfg_js.replace("['dry', 'test'].includes(b.mode)", "['dry', 'test', 'live'].includes(b.mode)")
                  .replace("'TODO your name'", "'Test Sender'").replace("'TODO business name and postal address'", "'1 Test Street, Lagos'"))
    cfg = code(w, "Config", cfg_js, (240, 300))
    sent = w.add("Sent today", "n8n-nodes-base.httpRequest", {
        "method": "GET",
        "url": "=" + SB + "/outreach_leads?select=id,campaign&last_sent_at=gte.{{ $('Config').first().json.startOfDay }}",
        "authentication": "predefinedCredentialType", "nodeCredentialType": "supabaseApi", "options": {"timeout": 30000}},
        (480, 300), ver=4.2, creds=base.C["sb"], alwaysOutputData=True)
    plan = code(w, "Plan batch", PLAN_JS, (720, 300))
    room = if_node(w, "Room left today?", "={{ $json.n > 0 }}", "boolean", "true", (960, 300))
    due = w.add("Fetch due leads", "n8n-nodes-base.httpRequest", {
        "method": "GET",
        "url": "=" + SB + "/outreach_due?select=*&order=step.desc,prio.asc,next_send_at.asc.nullslast,created_at.asc&limit=100",
        "authentication": "predefinedCredentialType", "nodeCredentialType": "supabaseApi", "options": {"timeout": 30000}},
        (1200, 300), ver=4.2, creds=base.C["sb"])
    compose = code(w, "Compose", COMPOSE_JS, (1440, 300))
    loop = w.add("Loop Over Items", "n8n-nodes-base.splitInBatches", {"batchSize": 1, "options": {}}, (1680, 300), ver=3)
    sending = if_node(w, "Send for real or test?", "={{ $json.mode !== 'dry' }}", "boolean", "true", (1920, 300))
    first = if_node(w, "First email?", "={{ $json.step === 0 }}", "boolean", "true", (2160, 200))
    if stub_path:
        stub_js = "return [{ json: { id: 'stub-msg-' + Date.now(), threadId: 'stub-thread-' + Date.now() } }];"
        send = w.add("Gmail - send first email", "n8n-nodes-base.code", {"jsCode": stub_js}, (2400, 100), ver=2)
        reply = w.add("Gmail - reply in same thread", "n8n-nodes-base.code", {"jsCode": stub_js}, (2400, 300), ver=2)
    else:
        send = w.add("Gmail - send first email", "n8n-nodes-base.gmail", {
            "resource": "message", "operation": "send", "sendTo": "={{ $json.to }}", "subject": "={{ $json.subject }}",
            "emailType": "text", "message": "={{ $json.body }}",
            "options": {"appendAttribution": False, "senderName": "={{ $json.senderName }}"}}, (2400, 100), ver=2.1)
        reply = w.add("Gmail - reply in same thread", "n8n-nodes-base.gmail", {
            "resource": "message", "operation": "reply", "messageId": "={{ $json.gmail_message_id }}",
            "emailType": "text", "message": "={{ $json.body }}",
            "options": {"appendAttribution": False, "senderName": "={{ $json.senderName }}", "replyToRecipientsOnly": True}}, (2400, 300), ver=2.1)
    live = if_node(w, "Live (not test)?", "={{ $('Loop Over Items').item.json.mode === 'live' }}", "boolean", "true", (2640, 200))
    upd = w.add("Build update", "n8n-nodes-base.code", {"mode": "runOnceForEachItem", "jsCode": BUILD_UPDATE_JS.strip()}, (2880, 100), ver=2)
    patch = w.add("Record send", "n8n-nodes-base.httpRequest", {
        "method": "PATCH", "url": "=" + SB + "/outreach_leads?id=eq.{{ $json.id }}",
        "authentication": "predefinedCredentialType", "nodeCredentialType": "supabaseApi",
        "sendHeaders": True, "headerParameters": {"parameters": [{"name": "Prefer", "value": "return=minimal"}]},
        "sendBody": True, "specifyBody": "json", "jsonBody": "={{ JSON.stringify($json.patch) }}", "options": {"timeout": 30000}},
        (3120, 100), ver=4.2, creds=base.C["sb"])
    wait = w.add("Pause between emails", "n8n-nodes-base.wait",
                 {"resume": "timeInterval", "amount": "={{ 60 + Math.floor(Math.random() * 90) }}", "unit": "seconds"},
                 (3360, 200), ver=1.1, webhookId=str(base.uuid.uuid4()))
    w.chain(sched, cfg)
    w.chain(hook, cfg)
    w.chain(cfg, sent, plan, room)
    w.link(room, due, 0)
    w.chain(due, compose, loop)
    w.link(loop, sending, 1)             # "loop" output of Loop Over Items
    w.link(sending, first, 0)
    w.link(sending, loop, 1)             # dry run: preview only, next lead
    w.link(first, send, 0)
    w.link(first, reply, 1)
    w.link(send, live)
    w.link(reply, live)
    w.link(live, upd, 0)
    w.link(live, wait, 1)                # test mode: no database update
    w.chain(upd, patch, wait)
    w.link(wait, loop)
    # Slack: one post per run, after the whole batch has been handled (the loop's "done" output)
    s_first, _ = notify(w, "Run summary", r"""
const cfg = $('Config').first().json;
if (cfg.mode === 'dry') return '';
const plan = $('Plan batch').first().json;
const leads = $('Compose').all().map(i => i.json);
if (!leads.length) return '';
const lines = leads.map(l => '- ' + l.hotel + ': ' + (l.contact_name || 'team inbox') + (l.campaign && l.campaign !== 'main' ? ' [' + l.campaign + ']' : '') + ' (email ' + (l.step + 1) + ' of 3)');
const head = cfg.mode === 'test'
  ? '*TEST send* (everything redirected to ' + cfg.testTo + '; no lead advanced)'
  : '*Outreach: ' + leads.length + ' email' + (leads.length > 1 ? 's' : '') + ' sent*';
const nExecNow = leads.filter(l => l.campaign === 'executives').length;
const today = cfg.mode === 'live' ? '\nSent today: ' + (plan.sentToday + leads.length - nExecNow) + ' of ' + cfg.dailyCap + ' (main cap) | executives: ' + (plan.sentExec + nExecNow) + ' of ' + plan.execCap : '';
return head + '\n' + lines.join('\n') + today;
""", (1920, 520))
    w.link(loop, s_first, 0)             # "done" output of Loop Over Items
    return w


def unsubscribe():
    w = WF("Alejo Outreach - Unsubscribe")
    path = path_secret("OUTREACH_UNSUB_PATH", "alejo-unsubscribe-")
    hook = w.add("Webhook", "n8n-nodes-base.webhook",
                 {"httpMethod": "GET", "path": path, "responseMode": "responseNode", "options": {}},
                 (0, 200), ver=2.1, webhookId=str(base.uuid.uuid4()))
    val = code(w, "Validate token", r"""
const t = String(($input.first().json.query || {}).t || '');
return [{ json: { valid: /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(t), token: t } }];
""", (240, 200))
    ok = if_node(w, "Valid token?", "={{ $json.valid }}", "boolean", "true", (480, 200))
    patch = w.add("Mark opted out", "n8n-nodes-base.httpRequest", {
        "method": "PATCH", "url": "=" + SB + "/outreach_leads?unsubscribe_token=eq.{{ $json.token }}",
        "authentication": "predefinedCredentialType", "nodeCredentialType": "supabaseApi",
        "sendHeaders": True, "headerParameters": {"parameters": [{"name": "Prefer", "value": "return=representation"}]},
        "sendBody": True, "specifyBody": "json", "jsonBody": '={{ JSON.stringify({ status: "opted_out", next_send_at: null }) }}',
        "options": {"timeout": 30000}}, (720, 100), ver=4.2, creds=base.C["sb"], alwaysOutputData=True, onError="continueRegularOutput")
    rows = code(w, "Suppression rows", r"""
const rows = $input.all().map(i => i.json).filter(r => r && r.contact_email)
  .map(r => ({ email: String(r.contact_email).toLowerCase(), reason: 'opted_out' }));
return [{ json: { rows } }];
""", (960, 100))
    has = if_node(w, "Any lead matched?", "={{ $json.rows.length > 0 }}", "boolean", "true", (1200, 100))
    sup = w.add("Add to suppression list", "n8n-nodes-base.httpRequest", {
        "method": "POST", "url": SB + "/outreach_suppressions?on_conflict=email",
        "authentication": "predefinedCredentialType", "nodeCredentialType": "supabaseApi",
        "sendHeaders": True, "headerParameters": {"parameters": [{"name": "Prefer", "value": "resolution=merge-duplicates,return=minimal"}]},
        "sendBody": True, "specifyBody": "json", "jsonBody": "={{ JSON.stringify($json.rows) }}", "options": {"timeout": 30000}},
        (1440, 0), ver=4.2, creds=base.C["sb"])
    page = ("<html><head><meta name='viewport' content='width=device-width,initial-scale=1'><title>Unsubscribed</title></head>"
            "<body style='font-family:system-ui,sans-serif;max-width:460px;margin:18vh auto;padding:0 20px;color:#1a1a1a'>"
            "<h2>You are unsubscribed</h2><p>You will not get any more emails from Alejo. Sorry for the interruption.</p></body></html>")
    respond = w.add("Confirm page", "n8n-nodes-base.respondToWebhook", {
        "respondWith": "text", "responseBody": page,
        "options": {"responseHeaders": {"entries": [{"name": "Content-Type", "value": "text/html; charset=utf-8"}]}}},
        (1680, 200), ver=1.1)
    w.chain(hook, val, ok)
    w.link(ok, patch, 0)
    w.link(ok, respond, 1)               # a bad token still gets the same page, so it cannot be used to probe tokens
    w.chain(patch, rows, has)
    w.link(has, sup, 0)
    w.link(has, respond, 1)
    w.link(sup, respond)
    u_first, _ = notify(w, "Unsubscribed", r"""
const rows = $('Suppression rows').first().json.rows || [];
return rows.length ? '*Unsubscribed*: ' + rows.map(r => r.email).join(', ') + '\nRemoved from the sequence and added to the suppression list.' : '';
""", (1680, 0))
    w.link(sup, u_first)
    return w


def replies():
    w = WF("Alejo Outreach - Replies")
    trig = w.add("Gmail Trigger", "n8n-nodes-base.gmailTrigger", {
        "pollTimes": {"item": [{"mode": "everyX", "value": 5, "unit": "minutes"}]}, "simple": True,
        "filters": {"labelIds": ["INBOX"]}, "options": {}}, (0, 200), ver=1.2)
    cls = w.add("Classify", "n8n-nodes-base.code", {"mode": "runOnceForEachItem", "jsCode": CLASSIFY_JS.strip()}, (240, 200), ver=2)
    find = w.add("Find the lead by thread", "n8n-nodes-base.httpRequest", {
        "method": "GET",
        "url": "=" + SB + "/outreach_leads?select=id,contact_name,contact_email&gmail_thread_id=eq.{{ $json.threadId }}&limit=1",
        "authentication": "predefinedCredentialType", "nodeCredentialType": "supabaseApi", "options": {"timeout": 30000}},
        (480, 200), ver=4.2, creds=base.C["sb"], alwaysOutputData=True)
    decide = w.add("Decide", "n8n-nodes-base.code", {"mode": "runOnceForEachItem", "jsCode": DECIDE_JS.strip()}, (720, 200), ver=2)
    act = if_node(w, "Is it our lead?", "={{ !$json.skip }}", "boolean", "true", (960, 200))
    patch = w.add("Update lead", "n8n-nodes-base.httpRequest", {
        "method": "PATCH", "url": "=" + SB + "/outreach_leads?id=eq.{{ $json.id }}",
        "authentication": "predefinedCredentialType", "nodeCredentialType": "supabaseApi",
        "sendHeaders": True, "headerParameters": {"parameters": [{"name": "Prefer", "value": "return=minimal"}]},
        "sendBody": True, "specifyBody": "json",
        "jsonBody": '={{ JSON.stringify({ status: $json.status, next_send_at: null }) }}', "options": {"timeout": 30000}},
        (1200, 100), ver=4.2, creds=base.C["sb"])
    sup_if = if_node(w, "Bounce or opt-out?", "={{ $('Decide').item.json.suppress }}", "boolean", "true", (1440, 0))
    sup = w.add("Add to suppression list", "n8n-nodes-base.httpRequest", {
        "method": "POST", "url": SB + "/outreach_suppressions?on_conflict=email",
        "authentication": "predefinedCredentialType", "nodeCredentialType": "supabaseApi",
        "sendHeaders": True, "headerParameters": {"parameters": [{"name": "Prefer", "value": "resolution=merge-duplicates,return=minimal"}]},
        "sendBody": True, "specifyBody": "json",
        "jsonBody": "={{ JSON.stringify([{ email: $('Decide').item.json.email, reason: $('Decide').item.json.kind }]) }}",
        "options": {"timeout": 30000}}, (1680, 0), ver=4.2, creds=base.C["sb"])
    note_if = if_node(w, "Tell the team?", "={{ $('Decide').item.json.notify }}", "boolean", "true", (1440, 220))
    tg = base.tg_send(w, "Telegram alert", base.STAFF_CHAT_ID, "={{ $('Decide').item.json.text }}", (1680, 220))
    w.chain(trig, cls, find, decide, act)
    w.link(act, patch, 0)
    w.link(patch, sup_if)
    w.link(sup_if, sup, 0)
    w.link(patch, note_if)
    w.link(note_if, tg, 0)
    r_first, _ = notify(w, "Reply event", "return $('Decide').item.json.slack;", (1440, 420), each=True)
    w.link(patch, r_first)
    return w


# ============================================================ Slack notifications
NOTIFY_JS = r"""
// The ONLY place that knows the Slack channel. Empty channel = say nothing (so every workflow is safe before the channel exists).
const CHANNEL_ID = '__CHANNEL__';          // SLACK_OUTREACH_CHANNEL_ID in .env, written here by the builder
const text = String(($input.first().json || {}).text || '').slice(0, 3500);
if (!CHANNEL_ID || !text) return [];
return [{ json: { channel: CHANNEL_ID, text } }];
"""


def notify_workflow():
    """Sub-workflow every other outreach workflow calls: {text} in, Slack message out."""
    w = base.WF("Alejo Outreach - Notify")
    trig = w.add("When called", "n8n-nodes-base.executeWorkflowTrigger", {"inputSource": "passthrough"}, (0, 200), ver=1.1)
    pick = code(w, "Channel and text", NOTIFY_JS.replace("__CHANNEL__", ENV.get("SLACK_OUTREACH_CHANNEL_ID", "")), (240, 200))
    post = w.add("Post to Slack", "n8n-nodes-base.slack", {
        "authentication": "accessToken", "resource": "message", "operation": "post", "select": "channel",
        "channelId": {"__rl": True, "value": "={{ $json.channel }}", "mode": "id"}, "messageType": "text",
        "text": "={{ $json.text }}", "otherOptions": {"includeLinkToWorkflow": False}},
        (480, 200), ver=2.2, creds=SLACK_CRED, onError="continueRegularOutput")
    w.chain(trig, pick, post)
    return w


def error_alert():
    """n8n runs this whenever one of the outreach workflows fails (their errorWorkflow setting points here)."""
    w = base.WF("Alejo Outreach - Error Alert")
    trig = w.add("Error Trigger", "n8n-nodes-base.errorTrigger", {}, (0, 200), ver=1)
    f_first, _ = notify(w, "Failure", r"""
const e = $input.first().json || {};
const ex = e.execution || {}, wf = e.workflow || {};
const msg = String((ex.error && ex.error.message) || 'unknown error').slice(0, 400);
return ':rotating_light: *Workflow failed:* ' + (wf.name || '?') + '\nStep: ' + (ex.lastNodeExecuted || '?') + '\n' + msg + (ex.url ? '\n' + ex.url : '');
""", (240, 200))
    w.link(trig, f_first)
    return w


def daily_summary():
    w = WF("Alejo Outreach - Daily Summary")
    w.tz = "Africa/Lagos"
    sched = w.add("Weekdays 4:30pm", "n8n-nodes-base.scheduleTrigger",
                  {"rule": {"interval": [{"field": "cronExpression", "expression": "30 16 * * 1-5"}]}}, (0, 100), ver=1.2)
    hook = w.add("Summary on demand", "n8n-nodes-base.webhook",
                 {"httpMethod": "POST", "path": path_secret("OUTREACH_SUMMARY_PATH", "alejo-outreach-sum-"),
                  "responseMode": "onReceived", "options": {}}, (0, 300), ver=2.1, webhookId=str(base.uuid.uuid4()))
    stats = w.add("Outreach stats", "n8n-nodes-base.httpRequest", {
        "method": "GET", "url": SB + "/outreach_stats?select=*", "authentication": "predefinedCredentialType",
        "nodeCredentialType": "supabaseApi", "options": {"timeout": 30000}}, (240, 200), ver=4.2, creds=base.C["sb"])
    s_first, _ = notify(w, "Daily summary", r"""
const s = $input.first().json;
return '*Outreach daily summary*\nEmails sent today: ' + s.sent_today + '\nIn sequence: ' + s.in_sequence + ' | finished: ' + s.sequence_finished
  + '\nReplies: ' + s.replied + ' | Bounces: ' + s.bounced + ' | Opt-outs: ' + s.opted_out
  + '\nReady to email now: ' + s.due_now + ' | Named leads in total: ' + s.named_leads;
""", (480, 200))
    w.chain(sched, stats)
    w.chain(hook, stats)
    w.link(stats, s_first)
    return w


# One-off reminders posted to Slack on their date (Lagos time, 08:30). To add one: append to this list and run
#   python execution/build_outreach_workflows.py --only reminders --activate
REMINDERS = [
    {"date": "2026-12-30",
     "text": "*Grow the January batch before 5 Jan.* The $5 Apify credit has reset. Open Claude Code and say "
             "\"add more hotels to the January batch\". First emails go out Tuesday 5 January at 08:00."},
    {"date": "2026-12-01",
     "text": "*Durem Lodge: chase the demo date.* They replied on 12 Nov that they would arrange a demo \"sometime in December\". "
             "If they have not confirmed a day, reply in the same Gmail thread today (search Gmail for \"Durem\") and offer two dates this week. "
             "Show what works today (the chat on the site / Telegram) and be upfront that WhatsApp is the next channel."},
]


def reminders():
    w = WF("Alejo Outreach - Reminders")
    w.tz = "Africa/Lagos"
    sched = w.add("Every morning 8:30", "n8n-nodes-base.scheduleTrigger",
                  {"rule": {"interval": [{"field": "cronExpression", "expression": "30 8 * * *"}]}}, (0, 200), ver=1.2)
    r_first, _ = notify(w, "Reminder", (
        "const today = new Date(Date.now() + 3600000).toISOString().slice(0, 10);      // today's date in Lagos (UTC+1)\n"
        "const due = " + json.dumps(REMINDERS) + ".filter(r => r.date === today);\n"
        "return due.length ? ':bell: *Reminder*\\n' + due.map(r => r.text).join('\\n\\n') : '';"), (240, 200))
    w.link(sched, r_first)
    return w


def merge_into_live(build_fn, refresh_code=(), refresh_url=()):
    """Add the new nodes/connections from the builder to a workflow that already exists in n8n WITHOUT overwriting the user's edits
    (Gmail credentials, Config values). Nodes named in refresh_code get their code replaced; existing connections are only added to."""
    new = build_fn()
    wid = find_workflow_id(new.name)
    if not wid:
        sys.exit(f"{new.name} does not exist yet; build it first")
    live = api("GET", f"/workflows/{wid}")
    have = {n["name"] for n in live["nodes"]}
    fresh = {n["name"]: n for n in new.nodes}
    added = [n["name"] for n in new.nodes if n["name"] not in have]
    live["nodes"].extend(n for n in new.nodes if n["name"] not in have)
    for n in live["nodes"]:
        if n["name"] in refresh_code and n["name"] in fresh:
            n["parameters"]["jsCode"] = fresh[n["name"]]["parameters"]["jsCode"]
        if n["name"] in refresh_url and n["name"] in fresh:
            n["parameters"]["url"] = fresh[n["name"]]["parameters"]["url"]
        if n["type"].endswith("executeWorkflow") and NOTIFY_WF_ID:
            n["parameters"]["workflowId"]["value"] = NOTIFY_WF_ID
    for src, c in new.conns.items():
        slots = live["connections"].setdefault(src, {"main": []})["main"]
        for i, targets in enumerate(c["main"]):
            while len(slots) <= i:
                slots.append([])
            slots[i].extend(t for t in targets if t not in slots[i])
    s = live["settings"]
    keep = {k: s[k] for k in ("executionOrder", "timezone", "saveDataSuccessExecution", "saveExecutionProgress") if k in s}
    if ERROR_WF_ID:
        keep["errorWorkflow"] = ERROR_WF_ID
    api("PUT", f"/workflows/{wid}", {"name": live["name"], "nodes": live["nodes"], "connections": live["connections"], "settings": keep})
    print(f"merged into live {new.name}: added {len(added)} nodes {added}; refreshed {sorted(set(refresh_code) & set(fresh))}")


def activate(wid, name):
    try:
        api("POST", f"/workflows/{wid}/activate")
        print("activated:", name)
    except SystemExit as e:
        print("could not activate", name, "-", str(e)[:200])


if __name__ == "__main__":
    only = sys.argv[sys.argv.index("--only") + 1] if "--only" in sys.argv else "all"
    merge = sys.argv[sys.argv.index("--merge") + 1] if "--merge" in sys.argv else None
    builds = {"sourcing": lead_sourcing, "people": people_to_leads, "sender": sender, "unsubscribe": unsubscribe,
              "replies": replies, "summary": daily_summary, "reminders": reminders}
    # Sender and Replies need the user's Gmail credential and stay INACTIVE; only the credential-free workflows are ever auto-activated.
    NEEDS_GMAIL = {"sender", "replies"}
    # Shared Slack plumbing first: the Notify workflow (knows the channel) and the error alert (every workflow's errorWorkflow).
    NOTIFY_WF_ID = upsert(notify_workflow())
    activate(NOTIFY_WF_ID, "Alejo Outreach - Notify")     # n8n only lets workflows call a sub-workflow that is published
    ERROR_WF_ID = upsert(error_alert())
    activate(ERROR_WF_ID, "Alejo Outreach - Error Alert")
    if not ENV.get("SLACK_OUTREACH_CHANNEL_ID"):
        print("NOTE: SLACK_OUTREACH_CHANNEL_ID is not set in .env, so Slack posts are skipped for now (run: outreach_run.py slack-setup)")
    if merge:
        # patch a live workflow the user may have edited: add what is new, keep their credentials and Config
        # code nodes the user never edits are refreshed from the builder; Config and credentials are never touched
        merge_into_live(builds[merge], refresh_code={"replies": {"Classify", "Decide"},
                                                      "sender": {"Compose", "Plan batch", "Run summary (text)"}}.get(merge, ()),
                         refresh_url={"sender": {"Fetch due leads", "Sent today"}}.get(merge, ()))
    else:
        for key, build_fn in builds.items():
            if only not in ("all", key):
                continue
            wf = build_fn()
            wid = upsert(wf)
            if "--activate" in sys.argv and key not in NEEDS_GMAIL:
                activate(wid, wf.name)
            elif key in NEEDS_GMAIL:
                print("left INACTIVE (attach your Gmail credential in n8n first):", wf.name)
    print("webhooks are under", ENV["N8N_BASE_URL"] + "/webhook/<OUTREACH_*_PATH in .env>")
