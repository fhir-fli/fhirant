#!/usr/bin/env python3
"""Phone check of the store deadlock found 2026-12-05.

  phone_race.py <out.tsv> <label> <tries> <mode>

Each try: force-stop the app, open it, tap Start, wait for /health, then
send at the same moment a search (GET /Patient?family=race, which loads
the uploaded search parameters outside any transaction) and a one-Patient
transaction Bundle (POST /), each with a 20 s limit; then GET /health
with 5 s. mode "race" sends both; mode "tx" sends only the transaction
(the control); mode "warm" first sends one search alone and waits for
it, so the store's setup is done, then sends both. One line per try, flushed. Experimentation mode (no
sign-in), through `adb forward tcp:18080 tcp:8080`.
"""
import json
import ssl
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

BASE = "https://127.0.0.1:18080"
CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE
HERE = Path(__file__).resolve().parent
UI = HERE.parent / "device_checks" / "ui.py"
SERIAL = "3C15B1003EJ00000"  # the OnePlus; another phone may be plugged in
PKG = "dev.fhirfli.fhirant.app"


def call(method, path, body=None, headers=None, timeout=20):
    req = urllib.request.Request(BASE + path, data=body, method=method,
                                 headers=headers or {})
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=timeout) as r:
            r.read()
            return r.status, time.monotonic() - t0
    except urllib.error.HTTPError as e:
        return e.code, time.monotonic() - t0
    except Exception as e:
        return f"error:{type(e).__name__}", time.monotonic() - t0


def sh(*a):
    return subprocess.run(list(a), capture_output=True, text=True)


def start_fresh():
    sh("adb", "-s", SERIAL, "shell", "am", "force-stop", PKG)
    time.sleep(2)
    sh("adb", "-s", SERIAL, "shell", "am", "start", "-n", f"{PKG}/dev.fhirfli.fhirant.MainActivity")
    time.sleep(6)
    sh("python3", str(UI), "tap", "Start")
    for i in range(60):
        time.sleep(0.25)
        if call("GET", "/health", timeout=2)[0] == 200:
            return i * 0.25
    return None


def main():
    out, label, tries, mode = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
    for t in range(1, tries + 1):
        up = start_fresh()
        if up is None:
            line = f"{label}\t{mode}\t{t}\tnot-up\t\t\t"
        else:
            body = json.dumps({"resourceType": "Bundle", "type": "transaction", "entry": [{
                "fullUrl": f"Patient/race-{t}",
                "resource": {"resourceType": "Patient", "id": f"race-{t}",
                             "name": [{"family": "Okello"}]},
                "request": {"method": "PUT", "url": f"Patient/race-{t}"}}]}).encode()
            res = {}
            if mode == "warm":
                call("GET", "/Patient?family=warm", None,
                     {"accept": "application/fhir+json"})
            th = [threading.Thread(target=lambda: res.__setitem__("tx", call(
                "POST", "/", body, {"content-type": "application/fhir+json"})))]
            if mode in ("race", "warm"):
                th.append(threading.Thread(target=lambda: res.__setitem__("search", call(
                    "GET", "/Patient?family=race", None, {"accept": "application/fhir+json"}))))
            for x in th:
                x.start()
            for x in th:
                x.join()
            health = call("GET", "/health", timeout=5)[0]
            tx = res["tx"]
            se = res.get("search", ("", 0))
            line = (f"{label}\t{mode}\t{t}\t{tx[0]}\t{tx[1]:.3f}\t{se[0]}\t{health}")
        with open(out, "a") as f:
            f.write(line + "\n")
        print(line, flush=True)
        sh("python3", str(UI), "tap", "Close")


if __name__ == "__main__":
    main()
