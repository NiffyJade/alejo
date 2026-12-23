"""Store a hotel's Flutterwave SECRET KEY so the WhatsApp agent can make payment links (sql/074_whatsapp_booking.sql).

  python -I -X utf8 execution/set_flutterwave_key.py <hotel-slug>

Reads <SLUG>_FLUTTERWAVE_SECRET_KEY from .env (put it there yourself, never paste it in chat), stores it in
hotel_secrets.flutterwave_secret_key (private, only the edge functions can read it) and never prints it.
Use the TEST-mode key first (FLWSECK_TEST-...); run this again with the live key when going live.
"""
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import supabase_admin as sa  # noqa: E402

ENV = Path(__file__).resolve().parent.parent / ".env"


def main(slug):
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,40}", slug):
        sys.exit("give the hotel's slug, for example: deerocket")
    name = slug.upper().replace("-", "_") + "_FLUTTERWAVE_SECRET_KEY"
    found = re.search(rf"^{name}=(.+)$", ENV.read_text(encoding="utf-8"), re.M)
    if not found:
        sys.exit(f"add {name}=<the secret key> to .env first")
    key = found.group(1).strip().strip('"').strip("'")
    if not re.fullmatch(r"FLWSECK(_TEST)?-[A-Za-z0-9_\-]{10,}(-X)?", key):
        sys.exit(f"{name} does not look like a Flutterwave secret key (it starts FLWSECK_TEST- or FLWSECK-)")
    mode = "TEST" if key.startswith("FLWSECK_TEST") else "LIVE"
    status, out = sa.call("POST", f"/projects/{sa.REF}/database/query", {
        "query": "insert into hotel_secrets (hotel_id, flutterwave_secret_key) select id, '" + key.replace("'", "''") + "' "
                 f"from hotels where slug = '{slug}' "
                 "on conflict (hotel_id) do update set flutterwave_secret_key = excluded.flutterwave_secret_key returning hotel_id"})
    if status >= 300 or not out:
        sys.exit(f"not saved (is sql/074 applied, and does {slug} exist?): status {status}")
    print(f"saved the {mode} key for {slug}. It is stored privately and was not printed.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
