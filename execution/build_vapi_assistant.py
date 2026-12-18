"""Create or update a Vapi test assistant: v2 "Hotel Receptionist (Nigeria v2)" (default), v3 "(Nigeria v3 names)" or v4 "(Nigeria v4 Scribe)".

v3 is v2 with a different speech recogniser: Speechmatics, given the Nigerian names in execution/nigerian_names.txt (each with "sounds like" hints) so a
caller's name is recognised without spelling, plus a prompt (execution/vapi_prompt_nigeria_v3.txt) that says the name back and spells only if corrected.
Azure Nigerian English stays on as the fallback if Speechmatics fails.
v4 is the same idea with ElevenLabs Scribe (scribe_v3_live), which takes only 50 names of up to 20 characters: execution/nigerian_names_top50.txt.
Result of the first v3 call: Speechmatics heard even plain English wrongly for a Nigerian speaker, much worse than Azure en-NG, so v3 is kept only for comparison.

It starts from the live "Hotel Receptionist (Nigeria test)" assistant (same voice, speech-to-text, tools and call settings), swaps in the prompt
from execution/vapi_prompt_nigeria_v2.txt (Pidgin matching, plain-English read-backs) and turns on call analysis (a summary, a pass/fail
success score and an outcome label for every call), so each real call can be judged afterwards.

The original test assistant and the baseline are never changed. Re-running updates v2 in place (matched by name).
Vapi's API sits behind Cloudflare and rejects Python's user agent, so every call goes through curl.

    python -I -X utf8 execution/build_vapi_assistant.py [v2|v3|v4|v5|v6] --dry-run     # show what would be sent
    python -I -X utf8 execution/build_vapi_assistant.py [v2|v3|v4|v5|v6]               # create / update that assistant
"""
import json, subprocess, sys, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
BASE_NAME = "Hotel Receptionist (Nigeria test)"
V3, V5, V6 = "v3" in sys.argv, "v5" in sys.argv, "v6" in sys.argv
V4 = "v4" in sys.argv or V5 or V6          # v5 = v4's settings under a new name: the Vapi dashboard's Talk button kept sending a stale saved copy of v4's prompt, a new assistant has none
# v6 = v5 with a different language model: on 2026-12-18 the first v5 call heard the name correctly (Scribe) but Claude Sonnet 4.5 wrote it back as "Oluwasean" and booked it that way
NAME = ("Hotel Receptionist (Nigeria v3 names)" if V3 else "Receptionist (Nigeria v6 GPT-4.1)" if V6 else "Receptionist (Nigeria v5 Scribe)" if V5 else "Hotel Receptionist (Nigeria v4 Scribe)" if V4
        else "Hotel Receptionist (Nigeria v2)")
PROMPT = "vapi_prompt_nigeria_v3.txt" if (V3 or V4) else "vapi_prompt_nigeria_v2.txt"     # v3 and v4 share the "say the name back, spell only if corrected" prompt
KEY = next((l.split("=", 1)[1].strip().strip('"') for l in (ROOT / ".env").read_text(encoding="utf-8").splitlines() if l.startswith("VAPI_API_KEY=")), "")
if not KEY:
    sys.exit("VAPI_API_KEY is not in .env")


def vapi(method, path, body=None):
    cmd = ["curl", "-s", "-m", "60", "-X", method, "-H", "Authorization: Bearer " + KEY, "-H", "Content-Type: application/json",
           "-w", "\n%{http_code}", "https://api.vapi.ai" + path]
    if body is not None:
        cmd += ["--data-binary", "@-"]
    r = subprocess.run(cmd, input=json.dumps(body) if body is not None else None, capture_output=True, text=True, encoding="utf-8")
    out, _, code = r.stdout.rpartition("\n")
    if not code.startswith("2"):
        sys.exit(f"Vapi {method} {path} -> {code}: {out[:600]}")
    return json.loads(out) if out.strip() else None


OUTCOMES = ["booked a room", "asked about rooms or prices", "asked a hotel question", "complaint or problem", "wanted a person", "could not understand", "other"]
ANALYSIS = {
    "summaryPlan": {"enabled": True, "messages": [
        {"role": "system", "content": "Summarise this hotel phone call in two short sentences: what the caller wanted and what happened. Note the language the caller used (English, Pidgin, other) and any words the receptionist had to ask to repeat."},
        {"role": "user", "content": "Transcript:\n\n{{transcript}}"}]},
    "successEvaluationPlan": {"enabled": True, "rubric": "PassFail", "messages": [
        {"role": "system", "content": "You judge a hotel receptionist's phone call. Answer true only if the caller got what they asked for, or was correctly handed to hotel staff, without the receptionist inventing facts, guessing a name, number or date, or leaving the caller confused. Answer false if the name the receptionist read back or booked is spelled differently from the letters the caller spelled."},
        {"role": "user", "content": "Transcript:\n\n{{transcript}}"}]},
    "structuredDataPlan": {"enabled": True, "messages": [
        {"role": "system", "content": "Extract the requested fields from this hotel phone call."},
        {"role": "user", "content": "Transcript:\n\n{{transcript}}"}],
        "schema": {"type": "object", "properties": {
            "outcome": {"type": "string", "enum": OUTCOMES},
            "caller_language": {"type": "string", "enum": ["english", "pidgin", "mixed", "other"]},
            "had_to_repeat": {"type": "boolean", "description": "true if the receptionist asked the caller to repeat something because it was not understood"},
            "handed_to_staff": {"type": "boolean"}}}},
}


def names_vocabulary():
    """execution/nigerian_names.txt -> Speechmatics custom vocabulary [{content, soundsLike?}], each name once."""
    seen, out = set(), []
    for line in (ROOT / "execution" / "nigerian_names.txt").read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, _, hints = line.partition("|")
        name = name.strip()
        if name.lower() in seen:
            continue
        seen.add(name.lower())
        item = {"content": name}
        like = [h.strip() for h in hints.split(",") if h.strip()]
        if like:
            item["soundsLike"] = like
        out.append(item)
    return out


def names_for_prompt():
    """Every name in nigerian_names.txt once, as one comma-separated line the assistant can match a heard name against."""
    return ", ".join(n["content"] for n in names_vocabulary())


def main():
    assistants = vapi("GET", "/assistant")
    base = next((a for a in assistants if a["name"] == BASE_NAME), None)
    if not base:
        sys.exit(f'"{BASE_NAME}" not found on this Vapi account')
    cfg = {k: v for k, v in base.items() if k not in ("id", "orgId", "createdAt", "updatedAt", "isServerUrlSecretSet", "latestVersion")}
    cfg["name"] = NAME
    prompt = (ROOT / "execution" / PROMPT).read_text(encoding="utf-8").strip()
    if V3 or V4:
        prompt += "\n\nCOMMON NIGERIAN NAMES (correct spellings, to match what you hear against): " + names_for_prompt() + "."
        cfg["model"]["temperature"] = 0.1                                          # a name must be repeated exactly, not reworded
    cfg["model"]["messages"] = [{"role": "system", "content": prompt}]
    if V6:
        cfg["model"]["provider"], cfg["model"]["model"] = "openai", "gpt-4.1"
    if V4:
        top = [l.strip() for l in (ROOT / "execution" / "nigerian_names_top50.txt").read_text(encoding="utf-8").splitlines() if l.strip() and not l.startswith("#")]
        assert len(top) <= 50 and all(len(t) <= 20 for t in top), "Scribe takes at most 50 terms of 20 characters"
        cfg["transcriber"] = {"provider": "11labs", "model": "scribe_v3_live", "language": "en", "keyterms": top,
                              "fallbackPlan": {"transcribers": [{"provider": "azure", "language": "en-NG"}]}}
    if V3:
        cfg["transcriber"] = {"provider": "speechmatics", "model": "default", "language": "en", "operatingPoint": "enhanced",
                              "customVocabulary": names_vocabulary(),
                              "fallbackPlan": {"transcribers": [{"provider": "azure", "language": "en-NG"}]}}
    cfg["analysisPlan"] = ANALYSIS
    cur = next((a for a in assistants if a["name"] == NAME), None)
    if "--dry-run" in sys.argv:
        print(("would update " + cur["id"]) if cur else "would create", NAME)
        show = {k: (v if k != "model" else {**v, "messages": ["<prompt, %d chars>" % len(cfg["model"]["messages"][0]["content"])]}) for k, v in cfg.items()}
        if V3:
            show["transcriber"] = {**cfg["transcriber"], "customVocabulary": "<%d names, e.g. %s>" % (len(cfg["transcriber"]["customVocabulary"]), cfg["transcriber"]["customVocabulary"][0])}
        if V4:
            show["transcriber"] = {**cfg["transcriber"], "keyterms": "<%d names>" % len(cfg["transcriber"]["keyterms"])}
        print(json.dumps(show, indent=1, ensure_ascii=False)[:3500])
        return
    res = vapi("PATCH", "/assistant/" + cur["id"], cfg) if cur else vapi("POST", "/assistant", cfg)
    print(("updated " if cur else "created ") + res["name"], res["id"])


main()
