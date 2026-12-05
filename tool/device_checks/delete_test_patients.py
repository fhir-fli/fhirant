#!/usr/bin/env python3
"""Delete the device checks' test Patients from the phone, within the
server's limit of 600 requests a minute per address (fhirant_server
maxRequests): a 429 waits for the next minute and tries again.

  delete_test_patients.py <out.tsv> <password>

Ids: speed-0000..speed-1999 (rust_crypto_speed.sh load), ladder-<n>-<i>
(transaction_ladder.py), probe-pad, probe-tx. Appends id and final
status per delete to <out.tsv> and flushes; then GETs every id and
prints how many still answer 200.
"""
import json
import ssl
import sys
import time
import urllib.error
import urllib.request

BASE = "https://127.0.0.1:18080"
CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE


def call(method, path, token=None, body=None):
    headers = {"content-type": "application/json"}
    if token:
        headers["authorization"] = f"Bearer {token}"
    while True:
        req = urllib.request.Request(BASE + path, data=body, method=method,
                                     headers=headers)
        try:
            with urllib.request.urlopen(req, context=CTX, timeout=60) as r:
                return r.status, r.read()
        except urllib.error.HTTPError as e:
            if e.code == 429:
                time.sleep(5)
                continue
            return e.code, e.read()


def main():
    out, password = sys.argv[1], sys.argv[2]
    _, data = call("POST", "/auth/login", body=json.dumps(
        {"username": "devcheck", "password": password}).encode())
    token = json.loads(data)["token"]
    ids = [f"speed-{i:04d}" for i in range(2000)]
    ids += [f"ladder-{n}-{i}" for n in (1, 5, 10, 25, 50, 100, 200)
            for i in range(n)]
    ids += ["probe-pad", "probe-tx"]
    with open(out, "a") as f:
        for pid in ids:
            status, _ = call("DELETE", f"/Patient/{pid}", token)
            f.write(f"{pid}\t{status}\n")
            f.flush()
    left = [pid for pid in ids
            if call("GET", f"/Patient/{pid}", token)[0] == 200]
    print(f"{len(ids)} ids, {len(left)} still answer 200: {left[:5]}",
          flush=True)


if __name__ == "__main__":
    main()
