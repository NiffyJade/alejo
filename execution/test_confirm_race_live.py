"""Two "Confirm" taps at the same moment must make ONE booking. Runs against the live database, on the BrightSide TEST hotel only,
with a made-up chat id and dates about 300 days ahead, and removes everything it created.

Usage (from the project root):   python -I -X utf8 execution/test_confirm_race_live.py [function] [rounds]
function defaults to telegram_confirm_booking (what the bot calls). Pass telegram_book_room to see the unprotected behaviour.
"""
import json
import sys
import threading
import urllib.request
from datetime import date, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import supabase_admin as sa  # noqa: E402

HOTEL = "00000000-0000-4000-8000-000000000001"      # BrightSide, the test hotel
CHAT = 999000777                                    # not a real Telegram chat
URL, KEY = sa.ENV["SUPABASE_URL"] + "/rest/v1", sa.ENV["SUPABASE_SERVICE_KEY"]


def rest(method, path, body=None, prefer=None):
    h = {"apikey": KEY, "authorization": "Bearer " + KEY, "content-type": "application/json", "user-agent": "alejo-test/1.0"}
    if prefer:
        h["prefer"] = prefer
    req = urllib.request.Request(URL + path, data=json.dumps(body).encode() if body is not None else None, method=method, headers=h)
    with urllib.request.urlopen(req, timeout=60) as r:
        txt = r.read().decode()
        return json.loads(txt) if txt else None


def guests():
    return rest("GET", f"/guests?hotel_id=eq.{HOTEL}&telegram_chat_id=eq.{CHAT}&select=id,name")


def cleanup():
    for g in guests():
        assert g["name"].startswith("Test "), "refusing to delete a guest that is not test data"
        rest("DELETE", f"/bookings?hotel_id=eq.{HOTEL}&guest_id=eq.{g['id']}")
        rest("DELETE", f"/guests?hotel_id=eq.{HOTEL}&id=eq.{g['id']}")
    rest("DELETE", f"/booking_drafts?hotel_id=eq.{HOTEL}&chat_id=eq.{CHAT}")


def one_round(fn, n):
    cleanup()
    room = rest("GET", f"/room_types?hotel_id=eq.{HOTEL}&active=is.true&total_rooms=gte.2&select=name&order=name&limit=1")[0]["name"]
    d_in = date.today() + timedelta(days=300 + n * 3)
    d_out = d_in + timedelta(days=1)
    rest("POST", "/booking_drafts", {"hotel_id": HOTEL, "chat_id": CHAT, "guest_name": "Test Race", "phone": "+2348000000000",
                                     "room_type": room, "check_in": str(d_in), "check_out": str(d_out)}, prefer="return=minimal")
    args = {"p_hotel": HOTEL, "p_chat_id": CHAT, "p_name": "Test Race", "p_phone": "+2348000000000", "p_verified": False,
            "p_room_type": room, "p_check_in": str(d_in), "p_check_out": str(d_out)}
    out, gate = [None, None], threading.Barrier(2)

    def tap(i):
        gate.wait()
        out[i] = rest("POST", "/rpc/" + fn, args)

    ts = [threading.Thread(target=tap, args=(i,)) for i in (0, 1)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    ids = [g["id"] for g in guests()]
    made = len(rest("GET", f"/bookings?hotel_id=eq.{HOTEL}&guest_id=in.({','.join(ids)})&select=id")) if ids else 0
    print(f"round {n + 1}: bookings made = {made}; answers = {sorted(str(o and (o.get('ok') or o.get('reason'))) for o in out)}")
    return made


if __name__ == "__main__":
    fn = sys.argv[1] if len(sys.argv) > 1 else "telegram_confirm_booking"
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 3
    if guests() and not all(g["name"].startswith("Test ") for g in guests()):
        sys.exit("the test chat id is in use by a real guest")
    try:
        results = [one_round(fn, n) for n in range(rounds)]
    finally:
        cleanup()
    ok = all(m == 1 for m in results)
    print("PASS: one booking per double tap" if ok else "FAIL: a double tap did not make exactly one booking")
    sys.exit(0 if ok else 1)
