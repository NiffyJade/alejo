"""Tests for execution/telegram_sender.py with a pretend Telegram (nothing is sent to anyone).  Run: python execution/test_telegram_sender.py
(not with -I: the telethon package lives in the user's site-packages)."""
import asyncio
import importlib.util
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

from telethon import errors

spec = importlib.util.spec_from_file_location("sender", Path(__file__).resolve().parent / "telegram_sender.py")
S = importlib.util.module_from_spec(spec)
spec.loader.exec_module(S)


class FakeClient:
    """Answers the two Telegram requests the sender makes and records what it was asked to do."""
    def __init__(self, users=None, send_error=None, import_error=None):
        self.users, self.send_error, self.import_error = users if users is not None else [SimpleNamespace(id=555)], send_error, import_error
        self.sent, self.requests = [], []

    async def __call__(self, request):
        self.requests.append(type(request).__name__)
        if type(request).__name__ == "ImportContactsRequest":
            if self.import_error:
                raise self.import_error
            return SimpleNamespace(users=self.users)
        return SimpleNamespace()

    async def send_message(self, user, text, **kw):
        if self.send_error:
            raise self.send_error
        self.sent.append((user.id, text, kw))


ITEM = {"id": 7, "phone": "+2348031110000", "text": "Hello Chidera"}
run = lambda c: asyncio.run(c)


class Deliver(unittest.TestCase):
    def test_sent_and_contact_removed(self):
        c = FakeClient()
        self.assertEqual(run(S.deliver(c, ITEM)), ("sent", 555, None))
        self.assertEqual(c.sent, [(555, "Hello Chidera", {"link_preview": False})])
        self.assertEqual(c.requests, ["ImportContactsRequest", "DeleteContactsRequest"], "the guest is removed from the account's contacts again")

    def test_contact_removed_even_when_sending_fails(self):
        c = FakeClient(send_error=errors.UserPrivacyRestrictedError(request=None))
        self.assertEqual(run(S.deliver(c, ITEM))[0], "failed")
        self.assertIn("DeleteContactsRequest", c.requests)

    def test_not_on_telegram(self):
        c = FakeClient(users=[])
        self.assertEqual(run(S.deliver(c, ITEM))[0], "not_on_telegram")
        self.assertEqual(c.sent, [])

    def test_invalid_number(self):
        self.assertEqual(run(S.deliver(FakeClient(import_error=errors.PhoneNumberInvalidError(request=None)), ITEM))[0], "bad_number")

    def test_too_many_messages_is_retry_with_the_flood_note(self):
        self.assertEqual(run(S.deliver(FakeClient(import_error=errors.PeerFloodError(request=None)), ITEM)), ("retry", None, "PEER_FLOOD"))
        r = run(S.deliver(FakeClient(send_error=errors.FloodWaitError(request=None, capture=90)), ITEM))
        self.assertEqual(r[0], "retry")
        self.assertTrue(r[2].startswith("FLOOD_WAIT"))

    def test_unknown_error_is_retry_and_leaks_nothing(self):
        r = run(S.deliver(FakeClient(send_error=RuntimeError("secret +2348031110000 Hello Chidera")), ITEM))
        self.assertEqual(r, ("retry", None, "RuntimeError"))


class Round(unittest.TestCase):
    def setUp(self):
        self.calls = []
        self._api, self._gap, self._save = S.api, S.GAP, S.save_contacts
        S.GAP = (0, 0)
        S.save_contacts = lambda c: None

        def fake_api(env, action, **kw):
            self.calls.append((action, kw))
            return {"items": [ITEM, {**ITEM, "id": 8, "phone": "+2348032220000"}]} if action == "claim" else {"ok": True}
        S.api = fake_api

    def tearDown(self):
        S.api, S.GAP, S.save_contacts = self._api, self._gap, self._save

    def test_round_sends_and_reports_each_line(self):
        c, state = FakeClient(), {"hour": [], "contacts": {}}
        self.assertEqual(run(S.one_round(c, {}, state)), 2)
        self.assertEqual([x for x in self.calls if x[0] == "done"], [("done", {"id": 7, "status": "sent", "note": None}), ("done", {"id": 8, "status": "sent", "note": None})])
        self.assertEqual(state["contacts"], {555: 8}, "who we messaged is remembered so a STOP can be recognised")

    def test_hourly_guard_puts_the_rest_back(self):
        c = FakeClient()

        async def go():
            now = asyncio.get_running_loop().time()
            return await S.one_round(c, {}, {"hour": [now] * S.MAX_PER_HOUR, "contacts": {}})
        self.assertEqual(run(go()), 0)
        self.assertEqual([x[1]["status"] for x in self.calls if x[0] == "done"], ["retry", "retry"])
        self.assertEqual(c.sent, [])


class Helpers(unittest.TestCase):
    def test_numbers_are_masked_in_the_log(self):
        self.assertEqual(S.mask("+2348031110000"), "***0000")
        self.assertEqual(S.mask(None), "?")

    def test_stop_words(self):
        for w in ("stop", "STOP", "Stop.", "unsubscribe", "please stop"):
            self.assertIn(w.strip().lower().strip(".!"), S.STOP_WORDS)
        self.assertNotIn("stop by later", S.STOP_WORDS)


if __name__ == "__main__":
    unittest.main(verbosity=1)
