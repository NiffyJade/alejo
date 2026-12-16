"""Build the Alejo staff app for Android (mobile/android).

  python -I execution/build_android_app.py                 the real app: mobile/dist/Alejo.apk (install on phones) and Alejo.aab (Google Play)
  python -I execution/build_android_app.py --url http://localhost:8077/app/index.html     a test build pointing at a local server

The first run makes the signing key (mobile/android/alejo-release.keystore, password added to .env). BACK BOTH UP: without them a new
version cannot be installed over the old one. Each run also writes website/.well-known/assetlinks.json, the website's proof that the
app is its own; it must be deployed (execution/deploy_vercel.py) or the app shows the browser's address bar.
On Google Play, Google signs the app again with its own key: put that key's SHA-256 (Play Console, App integrity) in .env as
ANDROID_PLAY_SHA256 and run this and the website deploy once more.
Needs Java 17+ and the Android SDK. Gradle is downloaded into .tmp/gradle on first use.
"""
import argparse
import hashlib
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / "mobile" / "android"
OUT = ROOT / "mobile" / "dist"
ENV = ROOT / ".env"
KEYSTORE = APP / "alejo-release.keystore"
ASSETLINKS = ROOT / "website" / ".well-known" / "assetlinks.json"
PACKAGE = "app.alejo.staff"
GRADLE = "8.14.9"


def env_value(name):
    if not ENV.exists():
        return ""
    for line in ENV.read_text(encoding="utf-8").splitlines():
        key, _, value = line.partition("=")
        if key.strip() == name:
            return value.strip().strip('"').strip("'")
    return ""


def sdk_dir():
    for d in (os.environ.get("ANDROID_HOME"), os.environ.get("ANDROID_SDK_ROOT"),
              str(Path(os.environ.get("LOCALAPPDATA", "")) / "Android" / "Sdk"), str(Path.home() / "Android" / "Sdk")):
        if d and (Path(d) / "platforms").is_dir():
            return d
    sys.exit("Android SDK not found: install Android Studio, or set ANDROID_HOME")


def gradle():
    home = ROOT / ".tmp" / "gradle"
    exe = home / f"gradle-{GRADLE}" / "bin" / ("gradle.bat" if os.name == "nt" else "gradle")
    if exe.exists():
        return str(exe)
    home.mkdir(parents=True, exist_ok=True)
    url = f"https://services.gradle.org/distributions/gradle-{GRADLE}-bin.zip"
    archive = home / "gradle.zip"
    print("downloading Gradle", GRADLE)
    urllib.request.urlretrieve(url, archive)
    want = urllib.request.urlopen(url + ".sha256").read().decode().strip()
    if hashlib.sha256(archive.read_bytes()).hexdigest() != want:
        sys.exit("Gradle download does not match its checksum")
    with zipfile.ZipFile(archive) as z:
        z.extractall(home)
    if os.name != "nt":
        exe.chmod(0o755)
    return str(exe)


def signing_password():
    """The key's password, making the key on the first run."""
    password = env_value("ANDROID_KEYSTORE_PASSWORD")
    if KEYSTORE.exists():
        if not password:
            sys.exit(f"{KEYSTORE.name} exists but ANDROID_KEYSTORE_PASSWORD is not in .env: restore it from your backup")
        return password
    if password:
        sys.exit(f"ANDROID_KEYSTORE_PASSWORD is set but {KEYSTORE} is missing: restore it from your backup "
                 "(a new key cannot update phones that already have the app)")
    password = secrets.token_urlsafe(24)
    subprocess.run(["keytool", "-genkeypair", "-keystore", str(KEYSTORE), "-storetype", "PKCS12", "-alias", "alejo", "-keyalg", "RSA",
                    "-keysize", "2048", "-validity", "10000", "-dname", "CN=Alejo, C=NG",
                    "-storepass:env", "ALEJO_KEYSTORE_PASSWORD", "-keypass:env", "ALEJO_KEYSTORE_PASSWORD"],
                   check=True, env={**os.environ, "ALEJO_KEYSTORE_PASSWORD": password})
    with ENV.open("a", encoding="utf-8") as f:
        f.write(f"\n# Android app signing key (mobile/android/alejo-release.keystore): back up both\nANDROID_KEYSTORE_PASSWORD={password}\n")
    print("made the signing key", KEYSTORE.name, "- back it up together with .env")
    return password


def write_assetlinks(password):
    listing = subprocess.run(["keytool", "-list", "-v", "-keystore", str(KEYSTORE), "-alias", "alejo", "-storepass:env", "ALEJO_KEYSTORE_PASSWORD"],
                             check=True, capture_output=True, text=True, env={**os.environ, "ALEJO_KEYSTORE_PASSWORD": password}).stdout
    prints = [re.search(r"SHA256:\s*([0-9A-F:]{95})", listing).group(1)]
    if env_value("ANDROID_PLAY_SHA256"):
        prints.append(env_value("ANDROID_PLAY_SHA256").upper())
    ASSETLINKS.parent.mkdir(parents=True, exist_ok=True)
    ASSETLINKS.write_text(json.dumps([{"relation": ["delegate_permission/common.handle_all_urls"],
                                       "target": {"namespace": "android_app", "package_name": PACKAGE, "sha256_cert_fingerprints": prints}}],
                                     indent=2) + "\n", encoding="utf-8")
    return prints


def main():
    args = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    args.add_argument("--url", help="start page for a test build")
    url = args.parse_args().url

    env = {**os.environ, "ANDROID_HOME": sdk_dir()}
    env.pop("ANDROID_SDK_ROOT", None)
    OUT.mkdir(parents=True, exist_ok=True)
    # the same bell the website uses
    res = APP / "app" / "src" / "main" / "res"
    shutil.copy2(ROOT / "website" / "app" / "icon-512.png", res / "drawable-xxhdpi" / "splash.png")
    shutil.copy2(ROOT / "website" / "app" / "icon-192.png", res / "mipmap-xxxhdpi" / "ic_launcher.png")

    password = signing_password()
    write_assetlinks(password)
    env.update(ALEJO_KEYSTORE=str(KEYSTORE), ALEJO_KEYSTORE_PASSWORD=password)

    command = [gradle(), "-p", str(APP), "--no-daemon", "--console=plain"]
    command += ["assembleRelease", f"-PalejoUrl={url}"] if url else ["assembleRelease", "bundleRelease"]
    subprocess.run(command, check=True, env=env)

    built = APP / "app" / "build" / "outputs"
    name = "Alejo-test" if url else "Alejo"
    shutil.copy2(built / "apk" / "release" / "app-release.apk", OUT / f"{name}.apk")
    print("built", OUT / f"{name}.apk")
    if not url:
        shutil.copy2(built / "bundle" / "release" / "app-release.aab", OUT / "Alejo.aab")
        print("built", OUT / "Alejo.aab")


if __name__ == "__main__":
    main()
