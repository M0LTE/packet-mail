#!/usr/bin/env python3
"""Asks the stores about a build, and promotes one on Google Play. Used by .github/workflows/ci.yml.

  stores.py testflight VERSION BUILD   prints "uploaded" if App Store Connect has that build, ready to submit
  stores.py play CODE                  prints "uploaded" if Google Play has had that version code uploaded
  stores.py promote CODE NOTES         releases that version code to Google Play production, with NOTES as en-GB "What's new"

Credentials come from the environment: ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8 for Apple,
PLAY_JSON (the service account's JSON key) for Google. Standard library and openssl only.
"""

import base64
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

APP = "m0lte.packetmail"
PLAY = f"https://androidpublisher.googleapis.com/androidpublisher/v3/applications/{APP}"


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def sign(key_pem, data):
    """SHA-256 signature by a PEM private key (RSA or EC), as DER from openssl."""
    with tempfile.NamedTemporaryFile("w", suffix=".pem", delete=False) as f:
        f.write(key_pem)
        path = f.name
    try:
        return subprocess.run(["openssl", "dgst", "-sha256", "-sign", path],
                              input=data, capture_output=True, check=True).stdout
    finally:
        os.unlink(path)


def der_to_raw(der, size=32):
    """An ECDSA DER signature (SEQUENCE of r, s) as the raw r||s a JWT wants."""
    def integer(i):
        assert der[i] == 0x02
        n = der[i + 1]
        return der[i + 2:i + 2 + n], i + 2 + n
    i = 2 if der[1] < 0x80 else 3
    r, i = integer(i)
    s, _ = integer(i)
    return r.lstrip(b"\0").rjust(size, b"\0") + s.lstrip(b"\0").rjust(size, b"\0")


def jwt(header, claims, key_pem, ec):
    signing_input = (b64url(json.dumps(header).encode()) + "." + b64url(json.dumps(claims).encode())).encode()
    sig = sign(key_pem, signing_input)
    return signing_input.decode() + "." + b64url(der_to_raw(sig) if ec else sig)


def request(method, url, token=None, body=None, form=None):
    headers = {}
    data = None
    if token:
        headers["Authorization"] = f"Bearer {token}"
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            text = resp.read().decode()
    except urllib.error.HTTPError as e:
        sys.exit(f"{method} {url.split('?')[0]} failed: {e.code} {e.read().decode()[:500]}")
    return json.loads(text) if text else {}


def apple_token():
    now = int(time.time())
    return jwt({"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"},
               {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 1200, "aud": "appstoreconnect-v1"},
               os.environ["ASC_KEY_P8"], ec=True)


def testflight(version, build):
    token = apple_token()
    api = "https://api.appstoreconnect.apple.com/v1"
    apps = request("GET", f"{api}/apps?filter[bundleId]={APP}", token)["data"]
    if not apps:
        sys.exit(f"App Store Connect has no app {APP}")
    query = urllib.parse.urlencode({"filter[app]": apps[0]["id"], "filter[version]": build,
                                    "filter[preReleaseVersion.version]": version})
    builds = request("GET", f"{api}/builds?{query}", token)["data"]
    if not builds:
        print("none")
        return
    attrs = builds[0]["attributes"]
    state = attrs.get("processingState")
    if attrs.get("expired"):
        sys.exit(f"Build {version} ({build}) has expired on TestFlight and can't be submitted. Release a new version.")
    if state != "VALID":
        sys.exit(f"Build {version} ({build}) is {state} on TestFlight. Re-run this job once Apple has processed it.")
    print("uploaded")


def play_token():
    account = json.loads(os.environ["PLAY_JSON"])
    now = int(time.time())
    assertion = jwt({"alg": "RS256", "typ": "JWT"},
                    {"iss": account["client_email"], "scope": "https://www.googleapis.com/auth/androidpublisher",
                     "aud": account["token_uri"], "iat": now, "exp": now + 1800},
                    account["private_key"], ec=False)
    return request("POST", account["token_uri"],
                   form={"grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer", "assertion": assertion})["access_token"]


def play(code):
    token = play_token()
    edit = request("POST", f"{PLAY}/edits", token, body={})["id"]
    try:
        # Every bundle ever uploaded, whether or not a track still offers it.
        bundles = request("GET", f"{PLAY}/edits/{edit}/bundles", token).get("bundles", [])
        tracks = request("GET", f"{PLAY}/edits/{edit}/tracks", token).get("tracks", [])
    finally:
        request("DELETE", f"{PLAY}/edits/{edit}", token)
    on = [t["track"] for t in tracks
          for r in t.get("releases", []) if str(code) in r.get("versionCodes", [])]
    uploaded = any(str(b.get("versionCode")) == str(code) for b in bundles)
    print(f"Version code {code}: {'uploaded' if uploaded else 'not uploaded'}, on tracks: {', '.join(on) or 'none'}",
          file=sys.stderr)
    print("uploaded" if uploaded else "none")


def promote(code, notes_path):
    with open(notes_path, encoding="utf-8") as f:
        notes = f.read()[:500]
    token = play_token()
    edit = request("POST", f"{PLAY}/edits", token, body={})["id"]
    release = {"versionCodes": [str(code)], "status": "completed",
               "releaseNotes": [{"language": "en-GB", "text": notes}]}
    request("PUT", f"{PLAY}/edits/{edit}/tracks/production", token,
            body={"track": "production", "releases": [release]})
    request("POST", f"{PLAY}/edits/{edit}:commit", token)
    print(f"Version code {code} released to production")


if __name__ == "__main__":
    cmd, args = sys.argv[1], sys.argv[2:]
    {"testflight": testflight, "play": play, "promote": promote}[cmd](*args)
