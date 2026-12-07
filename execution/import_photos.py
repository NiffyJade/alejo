"""Copy a list of pictures into a hotel's Alejo photos (sql/041), for example the ones already on its website.

  python -I -X utf8 execution/import_photos.py HOTEL_SLUG LIST.json            check only: downloads, changes nothing
  python -I -X utf8 execution/import_photos.py HOTEL_SLUG LIST.json --apply    upload and list them

LIST.json: [{"subject": "Pool", "url": "https://..."}, ...] in the order guests should see them. Running it again adds only
what is missing: a picture's file name comes from its address."""
import hashlib
import json
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import supabase_admin as sa  # noqa: E402

KINDS = {b"\xff\xd8\xff": ("jpg", "image/jpeg"), b"\x89PN": ("png", "image/png"), b"RIF": ("webp", "image/webp")}


def query(sql):
    status, out = sa.call("POST", f"/projects/{sa.REF}/database/query", {"query": sql})
    if status >= 300:
        sys.exit(f"database: {status} {str(out)[:300]}")
    return out


def literal(text):
    return "'" + str(text).replace("'", "''") + "'"


def download(url):
    parts = urllib.parse.urlsplit(url)
    safe = urllib.parse.urlunsplit(parts._replace(path=urllib.parse.quote(urllib.parse.unquote(parts.path))))
    with urllib.request.urlopen(urllib.request.Request(safe, headers={"User-Agent": "alejo-photo-import"}), timeout=90) as r:
        return r.read()


def service_key():
    status, keys = sa.call("GET", f"/projects/{sa.REF}/api-keys?reveal=true")
    if status >= 300:
        sys.exit("could not read the project keys")
    return next(k["api_key"] for k in keys if k.get("name") == "service_role")     # used here only, never printed


def main(argv):
    if len(argv) < 2:
        sys.exit(__doc__)
    slug, listing, apply = argv[0], json.loads(Path(argv[1]).read_text(encoding="utf-8")), "--apply" in argv
    rows = query(f"select id from hotels where slug = {literal(slug)}")
    if not rows:
        sys.exit("no hotel with that slug")
    hotel = rows[0]["id"]
    have = set()
    if query("select to_regclass('public.hotel_photos') is not null as ok")[0]["ok"]:
        have = {r["path"].split("/")[1].split(".")[0] for r in query(f"select path from hotel_photos where hotel_id = {literal(hotel)}")}
    elif apply:
        sys.exit("apply sql/041_hotel_photos.sql first")
    key = service_key() if apply else None
    base = f"https://{sa.REF}.supabase.co/storage/v1/object/hotel-photos/"

    done, skipped, failed, per = 0, 0, [], {}
    for i, item in enumerate(listing):
        subject, url = item["subject"].strip(), item["url"]
        name = hashlib.sha1(url.encode()).hexdigest()[:32]
        if name in have:
            skipped += 1
            continue
        try:
            data = download(url)
            kind = KINDS.get(data[:3])
            if not kind or len(data) > 5 * 1024 * 1024:
                raise ValueError("not a JPG, PNG or WebP under 5 MB")
            if apply:
                path = f"{hotel}/{name}.{kind[0]}"
                req = urllib.request.Request(base + path, data=data, method="POST",
                                             headers={"authorization": f"Bearer {key}", "apikey": key, "content-type": kind[1], "x-upsert": "true"})
                urllib.request.urlopen(req, timeout=120).read()
                # one second apart in list order, so "oldest first" is the order of the list
                query(f"insert into hotel_photos (hotel_id, subject, path, created_at) values ({literal(hotel)}, {literal(subject)}, {literal(path)}, "
                      f"now() - make_interval(secs => {len(listing) - i})) on conflict (path) do nothing")
            have.add(name)
            done += 1
            per[subject] = per.get(subject, 0) + 1
        except (urllib.error.URLError, ValueError, OSError) as e:
            failed.append(f"{url}: {e}")
    for subject, n in per.items():
        print(f"  {subject}: {n}")
    print(f"{'added' if apply else 'would add'} {done}, already there {skipped}, failed {len(failed)}")
    for f in failed[:10]:
        print("  FAILED", f)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
