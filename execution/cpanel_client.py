"""Small cPanel UAPI client for Dee Rocket's host (reads DEEROCKET_CPANEL_* from .env).
Signs in like the browser does (basic auth is refused by this host), then calls /execute/."""
import json, pathlib, urllib.parse, urllib.request, http.cookiejar, uuid

ROOT = pathlib.Path(__file__).resolve().parent.parent
HOST = "https://deerockethotel.com.ng:2083"
_UA = {"User-Agent": "Mozilla/5.0"}
_s = {}

def _env():
    d = {}
    for line in (ROOT / ".env").read_text(encoding="utf-8").splitlines():
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1); d[k.strip()] = v.strip()
    return d

def _session():
    if _s: return _s["op"], _s["tok"]
    e = _env()
    op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
    data = urllib.parse.urlencode({"user": e["DEEROCKET_CPANEL_USER"], "pass": e["DEEROCKET_CPANEL_PASSWORD"]}).encode()
    r = json.loads(op.open(urllib.request.Request(HOST + "/login/?login_only=1", data=data, headers=_UA), timeout=60).read())
    _s.update(op=op, tok=r["security_token"])
    return op, r["security_token"]

def uapi(module, func, **params):
    op, tok = _session()
    url = f"{HOST}{tok}/execute/{module}/{func}?" + urllib.parse.urlencode(params)
    return json.loads(op.open(urllib.request.Request(url, headers=_UA), timeout=120).read())

def uapi_post(module, func, **params):
    op, tok = _session()
    data = urllib.parse.urlencode(params).encode()
    return json.loads(op.open(urllib.request.Request(f"{HOST}{tok}/execute/{module}/{func}", data=data, headers=_UA), timeout=180).read())

def list_dir(d):
    return uapi("Fileman", "list_files", dir=d, include_mime=0, include_permissions=0).get("data") or []

def get_file(d, name):
    return (uapi("Fileman", "get_file_content", dir=d, file=name).get("data") or {}).get("content")

def save_file(d, name, content):
    return uapi_post("Fileman", "save_file_content", dir=d, file=name, content=content, from_charset="utf-8", to_charset="utf-8")

def upload(d, name, blob):
    op, tok = _session()
    b = uuid.uuid4().hex
    body = b"".join([f'--{b}\r\nContent-Disposition: form-data; name="dir"\r\n\r\n{d}\r\n'.encode(),
        f'--{b}\r\nContent-Disposition: form-data; name="file-1"; filename="{name}"\r\nContent-Type: application/octet-stream\r\n\r\n'.encode(),
        blob, f"\r\n--{b}--\r\n".encode()])
    h = dict(_UA); h["Content-Type"] = f"multipart/form-data; boundary={b}"
    return json.loads(op.open(urllib.request.Request(f"{HOST}{tok}/execute/Fileman/upload_files", data=body, headers=h), timeout=300).read())
