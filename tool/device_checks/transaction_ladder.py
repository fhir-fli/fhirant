#!/usr/bin/env python3
"""Find the transaction size at which the phone's server stops answering.

  transaction_ladder.py <out.tsv> <label> <password> <n> [<n> ...]

For each n: POST a transaction Bundle of n Patient PUTs (ids ladder-<n>-<i>,
each with a 4,000-character extension, as the speed load used), with a
60 s limit, then GET /health with a 5 s limit. Appends one line per step
(label, n, body bytes, status, seconds, health status) and flushes.
Stops at the first step whose health check fails: the server is wedged.
Uses https://127.0.0.1:18080 (adb forward tcp:18080 tcp:8080).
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


def call(method, path, body=None, headers=None, timeout=60):
    req = urllib.request.Request(BASE + path, data=body, method=method,
                                 headers=headers or {})
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=timeout) as r:
            data = r.read()
            return r.status, time.monotonic() - t0, data
    except urllib.error.HTTPError as e:
        return e.code, time.monotonic() - t0, e.read()
    except Exception as e:  # a timeout or a refused connection
        return f"error:{type(e).__name__}", time.monotonic() - t0, b""


def main():
    out, label, password, sizes = (sys.argv[1], sys.argv[2], sys.argv[3],
                                   [int(n) for n in sys.argv[4:]])
    status, _, data = call("POST", "/auth/login", json.dumps(
        {"username": "devcheck", "password": password}).encode(),
        {"content-type": "application/json"})
    token = json.loads(data)["token"]
    pad = "x" * 4000
    with open(out, "a") as f:
        for n in sizes:
            bundle = {"resourceType": "Bundle", "type": "transaction",
                      "entry": [{
                          "fullUrl": f"Patient/ladder-{n}-{i}",
                          "resource": {
                              "resourceType": "Patient",
                              "id": f"ladder-{n}-{i}",
                              "name": [{"family": "Okello"}],
                              "extension": [{"url": "http://example.org/pad",
                                             "valueString": pad}]},
                          "request": {"method": "PUT",
                                      "url": f"Patient/ladder-{n}-{i}"}}
                          for i in range(n)]}
            body = json.dumps(bundle).encode()
            status, secs, _ = call("POST", "/", body, {
                "authorization": f"Bearer {token}",
                "content-type": "application/fhir+json"})
            health, _, _ = call("GET", "/health", timeout=5)
            line = f"{label}\t{n}\t{len(body)}\t{status}\t{secs:.3f}\t{health}"
            f.write(line + "\n")
            f.flush()
            print(line, flush=True)
            if health != 200:
                break


if __name__ == "__main__":
    main()
