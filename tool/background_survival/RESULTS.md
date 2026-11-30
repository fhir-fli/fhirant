# Does the fhirant app keep serving off screen? (Android)

OnePlus CPH2749, Android 16, OxygenOS; release APK built from fhirant
1707815; the app's foreground service (type connectedDevice, wake and Wi-Fi
locks). `run.sh poll` checks GET /health over Wi-Fi every 10 s; the TSVs are
in runs/. One run per row, one phone.

| Run | Change from the run before | Checks answered | Outcome |
|---|---|---|---|
| 1 | off screen, plugged in | 60/60 | alive |
| 2 | screen locked (dozing) | 60/60 | alive |
| 3 | unplugged | 34/59 | killed 13:59:13, 5 min 20 s after unplug; `o-kill(6)`, importance 125 (foreground service), 268 MB |
| 5 | battery exemption (adb `deviceidle whitelist`) | 34/71 | killed 14:12:38, 5 min 10 s after unplug; `o-kill(6)`, 245 MB |
| 6 | app locked in Recents (card → More → Lock) | 184/184 | alive; unplugged 14:25:43–15:34:48 (69 min), no kill recorded, same pid, uptime past 4,168 s |

| 7 | fix build, Recents lock OFF, exemption on, cable IN, screen awake | 89/89 | alive 16:31–16:45, uptime to 937 s; no kill recorded. The raw TSV was deleted by mistake on 2026-09-21; the counts are from its summary line before deletion |

| 8 | fix build, Recents lock OFF, exemption on, cable out 11:21 (2026-09-22), locked | 87/88 | killed 11:28:50, 7 min 0 s after unplug (11:21:50), `o-kill(6)`, importance 125, 256 MB; answered again 11:29:05 with uptime 7 s, a fresh server started by the service; then 534 s with no miss, and still up (uptime 627 s) at 11:39 after replug. Down 10–21 s |

| 9 | build from main 41948bc (2026-10-18), Recents lock OFF (menu offered "Lock"), exemption on, cable out by 19:50:24, locked | 262/262 | alive; no miss, no restart: uptime 2,718 → 5,422 s over 19:36:52–20:21:56, about 31 min unplugged. No kill came, so the restart path was not exercised. Exit records before the run: `runs/run9_exit_info_before.txt` (none read after: phone off USB) |

Plugged in, the app was never killed: runs 1, 2 and 7, and 105 min for
sensorium (graiai/sensorium/PLAN.md 16.4). Every kill came after unplugging.

Run 4, the phone in normal use (2026-09-22, fix build, locked in Recents,
battery exemption on): unplugged 11:45:21–12:21:27. Checks 11:43:19–12:18,
208/208 answered, no restart (uptime 861 → 2,956 s, same pid 24875), slowest
0.6 s; no kill recorded (newest exit record is run 8's). Use while unplugged,
as Grey reported it: camera ~5 min, maps 3–4 min, a game a few min, web
5–10 min, Instagram 5–10 min, YouTube 5–10 min. Screen-on time was not
read from the phone.

Back button (`runs/back_button.tsv`, 15:37): the server survived, same
uptime count, the activity paused rather than finished. Two checks right
after pressing back got no answer within 8 s (15:37:36, 15:37:49); cause
unmeasured.

Defects seen:
- After each kill, Android restarted the process 19 s later with the
  foreground service up, and the server did not start: /health refused.
  FIXED (run 8): the service now runs `serverTaskCallback`
  (packages/fhirant/lib/src/services/server_task.dart), which starts the
  server when Android restarted the service and the user had left it on.
- POST_NOTIFICATIONS is never requested (dumpsys: granted=false) and the
  service's notification did not show. FIXED: Start asks; verified on the
  phone, granted=true and the "FHIR ANT Server" notification posted.
- The app does not ask for the battery exemption, and nothing tells the user
  to lock it in Recents. FIXED: after Start, when not exempt, a dialog opens
  the battery settings list and gives the Recents-lock steps; verified on the
  phone by following the dialog's own words (App battery usage → FHIR ANT →
  Allow background usage → Unrestricted), after which the exemption list
  held fhirant and the dialog read "Done". The dontkillmyapp.com link was
  not tapped.

The iPhone was not tested: Apple suspends an app about 5 s after it leaves
the screen, and no background mode covers serving network requests; the app
stops its server on pause.

## Handover after a restart (2026-11-29)

OnePlus CPH2749, installed release build 1.0.0 of 2026-10-29 (the restart
and open-the-app code has not changed in behaviour since), Experimentation
mode, plugged in. `poll_fast.sh` polled GET /health every ~0.6 s through
`adb forward`; raw polls and event times in `runs/handover-2026-11-29/`.
The process was ended with `adb shell am crash` (exit-info reason 4, APP
CRASH), standing in for the system's kill.

| Trial | Crash → serving again | App opened → server | Failed polls at the open |
|---|---|---|---|
| 1 | 2 failed polls; uptime 0 at +2.0 s | uptime reset to 0 within one poll | 0 |
| 2 | 2 failed polls; uptime 0 at +1.7 s | uptime reset to 0 at +0.85 s after the launch command | 0 |

- Android restarted the service ("The service has been restarted by Android
  OS") and `serverTaskCallback` served again within 2 s.
- Opening the app did NOT adopt the service's server, though CLAUDE.md says
  it does: the uptime went back to 0, one socket listened on 8080, and the
  dashboard's request log listed the polls, so the screen's engine was the
  one serving. Why the adopt branch did not run is not known: the release
  build logs nothing from Dart.
- The "Keep fhirant running" dialog was on screen after each open; the code
  shows it only after a tap on Start or its own button. Not explained.
- Not measured: whether the service's engine closed its store connection.
