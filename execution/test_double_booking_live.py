"""Can the website and Telegram both get the last room? Runs against the live database, on the BrightSide TEST hotel only, with
made-up guests and dates more than a year ahead, and removes everything it created. It calls the functions the two channels call
(website_book and web_check for the website, telegram_confirm_booking for the bot), so nothing is emailed or messaged.

Usage (from the project root):   python -I -X utf8 execution/test_double_booking_live.py
"""
import json
import sys
import threading
import urllib.parse
import urllib.request
from collections import Counter
from datetime import date, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import supabase_admin as sa  # noqa: E402

HOTEL = "00000000-0000-4000-8000-000000000001"      # BrightSide, the test hotel
ROOM = "Suite"
NAME = "Test Double"                                # every guest made here starts with this
CHATS = range(999100000, 999100200)                 # not real Telegram chats
URL, KEY = sa.ENV["SUPABASE_URL"] + "/rest/v1", sa.ENV["SUPABASE_SERVICE_KEY"]
failures, counter = [], iter(range(1, 10000))


def rest(method, path, body=None, prefer=None):
    h = {"apikey": KEY, "authorization": "Bearer " + KEY, "content-type": "application/json", "user-agent": "alejo-test/1.0"}
    if prefer:
        h["prefer"] = prefer
    req = urllib.request.Request(URL + path, data=json.dumps(body).encode() if body is not None else None, method=method, headers=h)
    with urllib.request.urlopen(req, timeout=60) as r:
        txt = r.read().decode()
        return json.loads(txt) if txt else None


def rpc(fn, **args):
    return rest("POST", "/rpc/" + fn, args)


def check(ok, what):
    print(("  ok    " if ok else "  FAIL  ") + what)
    if not ok:
        failures.append(what)


def stay(n):
    d = date.today() + timedelta(days=400 + n * 3)
    return str(d), str(d + timedelta(days=1))


def website(ci, co, qty=1, ref=None, phone=None):
    n = next(counter)
    return rpc("website_book", p_hotel=HOTEL, p_ref=ref or f"DBT-{n}", p_name=f"{NAME} Web", p_phone=phone or f"0700000{n:04d}", p_email=None,
               p_check_in=ci, p_check_out=co, p_rooms=[{"id": "t1", "qty": qty}], p_pay="bank_transfer")


def draft(ci, co):
    """What the bot holds after showing its summary: the guest has only to tap Confirm."""
    chat = CHATS[next(counter)]
    rest("POST", "/booking_drafts", {"hotel_id": HOTEL, "chat_id": chat, "guest_name": f"{NAME} TG", "phone": f"+234701{chat % 10000000:07d}",
                                     "room_type": ROOM, "check_in": ci, "check_out": co}, prefer="return=minimal")
    return chat


def confirm(chat, ci, co):
    return rpc("telegram_confirm_booking", p_hotel=HOTEL, p_chat_id=chat, p_name=f"{NAME} TG", p_phone=f"+234701{chat % 10000000:07d}",
               p_verified=False, p_room_type=ROOM, p_check_in=ci, p_check_out=co)


def taken(ci):
    return len(rest("GET", f"/bookings?hotel_id=eq.{HOTEL}&room_type=eq.{ROOM}&check_in=eq.{ci}&status=in.(booked,checked_in)&select=id"))


def one_left(n, total):
    """Fill all but one room for a fresh date."""
    ci, co = stay(n)
    assert website(ci, co, qty=total - 1)["booked"], "could not set up the date"
    return ci, co


def at_once(jobs):
    out, gate = [None] * len(jobs), threading.Barrier(len(jobs))

    def run(i):
        gate.wait()
        try:
            out[i] = jobs[i]()
        except Exception as e:                                       # a crash is a result too: it must be seen, not lost
            out[i] = {"crashed": type(e).__name__}

    ts = [threading.Thread(target=run, args=(i,)) for i in range(len(jobs))]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    return out


def won(kind, r):
    return bool(r and (r.get("booked") if kind == "website" else r.get("ok")))


def race(label, rounds, per_side, first, total):
    winners, bad = Counter(), []
    for k in range(rounds):
        ci, co = one_left(first + k, total)
        chats = [draft(ci, co) for _ in range(per_side)]
        jobs = [("website", lambda: website(ci, co)) for _ in range(per_side)] + [("telegram", lambda c=c: confirm(c, ci, co)) for c in chats]
        if k % 2:
            jobs.reverse()                                           # neither side always starts first
        out = at_once([j for _, j in jobs])
        got = [kind for (kind, _), r in zip(jobs, out) if won(kind, r)]
        refused = [r.get("reason") for (kind, _), r in zip(jobs, out) if r and not won(kind, r)]
        winners.update(got)
        if len(got) != 1 or taken(ci) != total or set(refused) != {"sold_out"}:
            bad.append((k + 1, got, taken(ci), out))
    check(not bad, f"{label}: {rounds} rounds, one winner every time (website won {winners['website']}, Telegram won {winners['telegram']}), the rest told sold out")
    for b in bad:
        print("        round", b[0], "winners", b[1], "rooms taken", b[2], b[3])


def run(total):
    print(f"\n1. The same instant, last {ROOM}")
    race("one website guest and one Telegram guest", 10, 1, 0, total)
    race("four of each", 4, 4, 20, total)

    print("\n2. One after the other")
    ci, co = one_left(40, total)
    chat = draft(ci, co)
    check(website(ci, co)["booked"], "website takes the last room")
    r = confirm(chat, ci, co)
    check(r.get("reason") == "sold_out" and taken(ci) == total, "then Telegram is told sold out")
    ci, co = one_left(41, total)
    check(confirm(draft(ci, co), ci, co).get("ok"), "Telegram takes the last room")
    full = rpc("web_check", p_hotel=HOTEL, p_token="dbt-a", p_who="dbt", p_check_in=ci, p_check_out=co, p_rooms=[{"id": "t1", "qty": 1}])
    check(bool(full.get("full")), "then the website's check before payment says the room is full")
    r = website(ci, co)
    check(not r["booked"] and r["reason"] == "sold_out" and taken(ci) == total, "and a website booking sent anyway is not entered")

    print("\n3. Website guest still paying when Telegram books")
    ci, co = one_left(50, total)
    held = rpc("web_check", p_hotel=HOTEL, p_token="dbt-b", p_who="dbt", p_check_in=ci, p_check_out=co, p_rooms=[{"id": "t1", "qty": 1}],
               p_hold=True, p_phone="07000009999", p_minutes=20)
    check(held.get("held") is True, "the website holds the last room for its guest")
    other = rpc("web_check", p_hotel=HOTEL, p_token="dbt-c", p_who="dbt2", p_check_in=ci, p_check_out=co, p_rooms=[{"id": "t1", "qty": 1}])
    check(bool(other.get("full")), "a second website visitor is told it is full")
    tg = confirm(draft(ci, co), ci, co)
    check(tg.get("reason") == "sold_out", "Telegram is told sold out while the hold lasts")
    caller = rpc("phone_book_room", p_hotel=HOTEL, p_name=f"{NAME} Phone", p_phone="07020000001", p_email=None, p_room_type=ROOM,
                 p_check_in=ci, p_check_out=co)
    check(caller.get("reason") == "sold_out", "and so is a phone caller")
    free = {r["room_type"]: r["available_rooms"] for r in rpc("bot_availability", p_hotel=HOTEL, p_check_in=ci, p_check_out=co)}
    check(free[ROOM] == 0 and rpc("rooms_free", p_hotel=HOTEL, p_type=ROOM, p_in=ci, p_out=co) == 1,
          "Telegram offers none, while the front desk still sees the free room")
    web = website(ci, co, phone="07000009999")
    check(web["booked"] and taken(ci) == total, "the website guest who was paying gets the room")

    print("\n4. The website sending a booking twice")
    ci, co = stay(60)
    first, again = website(ci, co, ref="DBT-same", phone="07000008888"), website(ci, co, ref="DBT-same", phone="07000008888")
    check(again.get("duplicate") is True and taken(ci) == 1, "the same reference again (refresh, retry) makes no second booking")
    twice = website(ci, co, ref="DBT-other", phone="07000008888")
    check(twice["booked"] and taken(ci) == 2 and twice["alert"].startswith("POSSIBLE DUPLICATE") and not first["alert"].startswith("POSSIBLE"),
          "sent again with a new reference: entered, and staff are warned of a possible duplicate")
    ci, co = stay(61)
    pair = at_once([lambda: website(ci, co, phone="07000007777"), lambda: website(ci, co, phone="07000007777")])
    check(sum(r["alert"].startswith("POSSIBLE DUPLICATE") for r in pair) == 1, "two forms at the same instant: one of them carries the warning")


def cleanup(made_channel):
    like = urllib.parse.quote(NAME + "*")
    guests = rest("GET", f"/guests?hotel_id=eq.{HOTEL}&name=like.{like}&select=id")
    rest("DELETE", f"/escalations?hotel_id=eq.{HOTEL}&caller_name=like.{like}")
    if guests:
        ids = ",".join(g["id"] for g in guests)
        rest("DELETE", f"/escalations?hotel_id=eq.{HOTEL}&guest_id=in.({ids})")
        rest("DELETE", f"/bookings?hotel_id=eq.{HOTEL}&guest_id=in.({ids})")
        rest("DELETE", f"/guests?hotel_id=eq.{HOTEL}&id=in.({ids})")
    rest("DELETE", f"/booking_drafts?hotel_id=eq.{HOTEL}&chat_id=gte.{CHATS.start}&chat_id=lt.{CHATS.stop}")
    rest("DELETE", f"/web_bookings?hotel_id=eq.{HOTEL}&reference=like.DBT-*")
    rest("DELETE", f"/web_holds?hotel_id=eq.{HOTEL}")
    if made_channel:
        rest("DELETE", f"/web_channels?hotel_id=eq.{HOTEL}")
    left = {t: len(rest("GET", f"/{t}?hotel_id=eq.{HOTEL}&{f}&select=hotel_id")) for t, f in (
        ("bookings", f"check_in=gte.{stay(0)[0]}"), ("guests", f"name=like.{like}"), ("escalations", f"caller_name=like.{like}"),
        ("web_bookings", "reference=like.DBT-*"), ("web_channels", "origins=not.is.null"))}
    print("\ncleanup, rows left behind:", {k: v for k, v in left.items() if v} or "none")


if __name__ == "__main__":
    if rest("GET", f"/web_channels?hotel_id=eq.{HOTEL}&select=hotel_id"):
        sys.exit("the test hotel already has a website channel; not touching it")
    if rest("GET", f"/bookings?hotel_id=eq.{HOTEL}&check_in=gte.{stay(0)[0]}&select=id&limit=1"):
        sys.exit("the test hotel already has bookings on the test dates; not touching them")
    rooms = rest("GET", f"/room_types?hotel_id=eq.{HOTEL}&name=eq.{ROOM}&select=total_rooms")[0]["total_rooms"]
    made = False
    try:
        # a channel with no key and no web address: nothing outside can use it
        rest("POST", "/web_channels", {"hotel_id": HOTEL, "room_map": {"t1": {"type": ROOM}}}, prefer="return=minimal")
        made = True
        run(rooms)
    finally:
        cleanup(made)
    print("PASS: no way of overselling was found" if not failures else f"FAIL: {len(failures)} check(s) failed")
    sys.exit(1 if failures else 0)
