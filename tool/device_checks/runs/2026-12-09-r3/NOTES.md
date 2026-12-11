# R3 phone check, 2026-12-09 (main aa617d4, release APK, OnePlus 3C15B1003EJ00000)

- try 1 (check-try1-experimentation): the phone's admin routes refuse everything in
  Experimentation mode, so the phone could not be registered. Script changed: the phone
  runs in Secure mode with an administrator (screens 07-30).
- try 2 (check-try2-no-base-url): registration and receiver PASS; Patient saved 21:41:04,
  screen off 21:41:05. The phone's first upload, 21:43:36, got 400 from /auth/token twice
  (access log and records): the laptop's cloud server was started without --base-url, and
  client_credentials.dart refuses every assertion when the server has no address
  ("this server has no address set, so no assertion can name it"). The 21:48:36 upload ran
  with the screen off but found the adb reverse gone (connection refused, records_last_error
  in status_midrun.json): another session's job on the same phone (an on-device model run,
  screen_runner, started 21:07) had removed the adb forwards and woken the screen.
  Stopped there: the cloud stopped, fhirant force-stopped on the phone, forward removed.
  Script now passes --base-url.
- Not yet shown: a record reaching the cloud with the screen off, or in Doze.
