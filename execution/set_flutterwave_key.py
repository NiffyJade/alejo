"""Store a hotel's Flutterwave keys so the WhatsApp agent can take payments (sql/074, sql/077).

  python -I -X utf8 execution/set_flutterwave_key.py <hotel-slug>

Reads from .env (put them there yourself):
  <SLUG>_FLUTTERWAVE_PUBLIC_KEY   FLWPUBK_TEST-... or FLWPUBK-...   (public; the payment page uses it. Enough on its own.)
  <SLUG>_FLUTTERWAVE_SECRET_KEY   FLWSECK_TEST-... or FLWSECK-...    (optional; only for the older payment-link route)
Stores them in hotel_secrets (private, only the edge functions read them). The secret key is never printed.
While a public key is stored the chat sends the guest to the Alejo payment page, so the secret key is not needed at all.
Run again with the live public key when going live.
"""
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import supabase_admin as sa  # noqa: E402

ENV = Path(__file__).resolve().parent.parent / ".env"


def grab(name, pattern, what):
    found = re.search(rf"^{name}=(.+)$", ENV.read_text(encoding="utf-8"), re.M)
    if not found:
        return None
    value = found.group(1).strip().strip('"').strip("'")
    if not re.fullmatch(pattern, value):
        sys.exit(f"{name} does not look like a Flutterwave {what}")
    return value


def main(slug):
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,40}", slug):
        sys.exit("give the hotel's slug, for example: deerocket")
    prefix = slug.upper().replace("-", "_") + "_FLUTTERWAVE_"
    pub = grab(prefix + "PUBLIC_KEY", r"FLWPUBK(_TEST)?-[A-Za-z0-9_\-]{10,}", "public key (it starts FLWPUBK_TEST- or FLWPUBK-)")
    sec = grab(prefix + "SECRET_KEY", r"FLWSECK(_TEST)?-[A-Za-z0-9_\-]{10,}(-X)?", "secret key (it starts FLWSECK_TEST- or FLWSECK-)")
    if not pub and not sec:
        sys.exit(f"add {prefix}PUBLIC_KEY=<the public key> to .env first")
    cols, vals = [], []
    for col, value in (("flutterwave_public_key", pub), ("flutterwave_secret_key", sec)):
        if value:
            cols.append(col)
            vals.append("'" + value.replace("'", "''") + "'")
    sets = ", ".join(f"{c} = excluded.{c}" for c in cols)
    status, out = sa.call("POST", f"/projects/{sa.REF}/database/query", {
        "query": f"insert into hotel_secrets (hotel_id, {', '.join(cols)}) select id, {', '.join(vals)} from hotels where slug = '{slug}' "
                 f"on conflict (hotel_id) do update set {sets} returning hotel_id"})
    if status >= 300 or not out:
        sys.exit(f"not saved (are sql/074 and sql/077 applied, and does {slug} exist?): status {status}")
    if pub:
        print(f"saved the {'TEST' if pub.startswith('FLWPUBK_TEST') else 'LIVE'} public key for {slug}.")
    if sec:
        print(f"saved the {'TEST' if sec.startswith('FLWSECK_TEST') else 'LIVE'} secret key for {slug} (stored privately, not printed).")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
