#!/usr/bin/env python3
"""Device check (2026-11-29): does a write the phone itself makes reach a
client bound by websocket to the phone's server?

Signs in at BASE, stores Subscription ID (websocket channel, CRITERIA),
binds a socket to it and writes one line per message to OUT, flushed as it
arrives, until SECONDS pass. The phone's certificate is self-signed, so it
is not checked. Python, not Dart: a Dart client cannot complete the TLS
handshake with the phone (CANNOT_PARSE_LEAF_CERT, 2026-11-29).

  subscriber_listen.py BASE USER PASSWORD ID CRITERIA OUT SECONDS
"""
import asyncio
import datetime
import ssl
import sys

import aiohttp


async def main(base, user, password, sid, criteria, out, seconds):
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    with open(out, "w") as f:
        def log(line):
            now = datetime.datetime.now(datetime.timezone.utc).isoformat()
            f.write(f"{now}\t{line}\n")
            f.flush()

        async with aiohttp.ClientSession(
            connector=aiohttp.TCPConnector(ssl=ctx)
        ) as s:
            r = await s.post(f"{base}/auth/login",
                             json={"username": user, "password": password})
            log(f"login {r.status}")
            if r.status != 200:
                return 1
            token = (await r.json())["token"]
            auth = {"authorization": f"Bearer {token}"}
            r = await s.put(
                f"{base}/Subscription/{sid}",
                headers={**auth, "content-type": "application/fhir+json"},
                json={"resourceType": "Subscription", "id": sid,
                      "status": "active", "reason": "device check",
                      "criteria": criteria, "channel": {"type": "websocket"}},
            )
            log(f"subscription {r.status}")
            ws_url = base.replace("https://", "wss://").replace("http://", "ws://")
            async with s.ws_connect(f"{ws_url}/ws", headers=auth) as ws:
                await ws.send_str(f"bind {sid}")
                log("listening")
                loop = asyncio.get_running_loop()
                end = loop.time() + seconds
                while (left := end - loop.time()) > 0:
                    try:
                        m = await ws.receive(timeout=left)
                    except asyncio.TimeoutError:
                        break
                    log(f"message {m.type.name} {m.data}")
                    if m.type in (aiohttp.WSMsgType.CLOSED,
                                  aiohttp.WSMsgType.ERROR):
                        break
            log("end")
    return 0


if __name__ == "__main__":
    a = sys.argv[1:]
    sys.exit(asyncio.run(main(a[0], a[1], a[2], a[3], a[4], a[5], int(a[6]))))
