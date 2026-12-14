#!/usr/bin/env python3
"""Create ad-hoc signing credentials for EAS non-interactively via the App Store Connect API.

Env: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH (.p8), BUNDLE_ID, OUT_DIR
Writes: OUT_DIR/dist.p12 (+password), OUT_DIR/adhoc.mobileprovision, credentials.json (cwd).
Never prints secret material.
"""
import base64, json, os, secrets, subprocess, sys, time, urllib.request, urllib.error
import jwt  # pyjwt

API = "https://api.appstoreconnect.apple.com/v1"
key_id, issuer, key_path = os.environ["ASC_KEY_ID"].strip(), os.environ["ASC_ISSUER_ID"].strip(), os.environ["ASC_KEY_PATH"]
bundle, out = os.environ["BUNDLE_ID"], os.environ.get("OUT_DIR", "/tmp/creds")
os.makedirs(out, exist_ok=True)

def token():
    now = int(time.time())
    return jwt.encode({"iss": issuer, "iat": now, "exp": now + 1100, "aud": "appstoreconnect-v1"},
                      open(key_path).read(), algorithm="ES256", headers={"kid": key_id, "typ": "JWT"})

def call(method, path, body=None):
    req = urllib.request.Request(API + path, method=method, data=json.dumps(body).encode() if body else None,
                                 headers={"Authorization": f"Bearer {token()}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req) as r:
            t = r.read()
            return json.loads(t) if t else {}
    except urllib.error.HTTPError as e:
        print(f"ASC {method} {path} -> {e.code}: {e.read().decode()[:600]}", file=sys.stderr)
        raise

def sh(*a):
    subprocess.run(a, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

# 1) bundle id
b = call("GET", f"/bundleIds?filter[identifier]={bundle}&limit=5")["data"]
b = [x for x in b if x["attributes"]["identifier"] == bundle]
if b:
    bid = b[0]["id"]; print("bundle id exists")
else:
    bid = call("POST", "/bundleIds", {"data": {"type": "bundleIds", "attributes": {"identifier": bundle, "name": "Junior Car", "platform": "IOS"}}})["data"]["id"]
    print("bundle id created")

# 2) distribution certificate (new one each run is wasteful: reuse via cache file if given)
key = f"{out}/dist.key"; csr = f"{out}/dist.csr"
sh("openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", csr, "-subj", "/CN=Junior Car Dist/O=Sharabi Labs/C=IL")
csr_b64 = "".join(l for l in open(csr).read().splitlines() if "-----" not in l)
try:
    cert = call("POST", "/certificates", {"data": {"type": "certificates", "attributes": {"certificateType": "DISTRIBUTION", "csrContent": csr_b64}}})["data"]
except urllib.error.HTTPError:
    cert = call("POST", "/certificates", {"data": {"type": "certificates", "attributes": {"certificateType": "IOS_DISTRIBUTION", "csrContent": csr_b64}}})["data"]
open(f"{out}/dist.cer", "wb").write(base64.b64decode(cert["attributes"]["certificateContent"]))
sh("openssl", "x509", "-inform", "DER", "-in", f"{out}/dist.cer", "-out", f"{out}/dist.pem")
pw = secrets.token_hex(12)
sh("openssl", "pkcs12", "-export", "-legacy", "-inkey", key, "-in", f"{out}/dist.pem", "-out", f"{out}/dist.p12", "-passout", f"pass:{pw}")
print("distribution certificate created")

# 3) devices
devs = [d for d in call("GET", "/devices?limit=200")["data"] if d["attributes"].get("status") == "ENABLED" and d["attributes"].get("platform") in ("IOS", "UNIVERSAL")]
print(f"devices: {len(devs)} ({', '.join(d['attributes']['name'] for d in devs)})")
if not devs:
    sys.exit("no registered iPhone devices in the Apple account")

# 4) ad-hoc profile
prof = call("POST", "/profiles", {"data": {"type": "profiles", "attributes": {"name": f"Junior Car AdHoc {int(time.time())}", "profileType": "IOS_APP_ADHOC"},
    "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": bid}},
                      "certificates": {"data": [{"type": "certificates", "id": cert["id"]}]},
                      "devices": {"data": [{"type": "devices", "id": d["id"]} for d in devs]}}}})["data"]
open(f"{out}/adhoc.mobileprovision", "wb").write(base64.b64decode(prof["attributes"]["profileContent"]))
print("ad-hoc profile created")

json.dump({"ios": {"provisioningProfilePath": f"{out}/adhoc.mobileprovision",
                   "distributionCertificate": {"path": f"{out}/dist.p12", "password": pw}}}, open("credentials.json", "w"))
print("credentials.json written")
