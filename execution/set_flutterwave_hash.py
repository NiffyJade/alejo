"""Set up a hotel's Flutterwave webhook secret hash (sql/048_flutterwave_webhook.sql).

  python -I -X utf8 execution/set_flutterwave_hash.py <hotel-slug>

Makes a random hash if .env has none yet (<SLUG>_FLUTTERWAVE_SECRET_HASH), stores only its sha256 in the database, and prints
the webhook address. The hash itself is never printed: copy it from .env into Flutterwave (Settings > Webhooks > Secret hash).
"""
import hashlib
import re
import secrets
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import supabase_admin as sa  # noqa: E402

ENV = Path(__file__).resolve().parent.parent / ".env"


def main(slug):
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,40}", slug):
        sys.exit("give the hotel's slug, for example: brightside")
    name = slug.upper().replace("-", "_") + "_FLUTTERWAVE_SECRET_HASH"
    text = ENV.read_text(encoding="utf-8")
    found = re.search(rf"^{name}=(.+)$", text, re.M)
    value = found.group(1).strip() if found else secrets.token_urlsafe(32)
    if not found:
        ENV.write_text(text + ("" if text.endswith("\n") else "\n") + f"{name}={value}\n", encoding="utf-8")
    digest = hashlib.sha256(value.encode()).hexdigest()
    status, out = sa.call("POST", f"/projects/{sa.REF}/database/query",
                          {"query": f"update web_channels w set flw_hash = '{digest}' from hotels h where h.id = w.hotel_id and h.slug = '{slug}' returning w.hotel_id"})
    if status >= 300 or not out:
        sys.exit(f"not saved (does {slug} have a website channel, and is sql/048 applied?): {str(out)[:200]}")
    print(f"saved. The secret hash is in .env under {name}")
    print(f"webhook address: https://{sa.REF}.supabase.co/functions/v1/flutterwave-webhook")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
