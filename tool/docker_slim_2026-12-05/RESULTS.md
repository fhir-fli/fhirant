# Docker runtime on an empty base (2026-12-05)

The server image's runtime stage was `dart:stable`: the whole Dart SDK,
which a compiled server never runs, and a `chown -R` that wrote /app a
second time. It is now `FROM scratch` with the Dart image's `/runtime/`
(glibc, the loader, DNS, CA certificates; the pattern the Docker Hub `dart`
page gives, docker-library/docs `dart/content.md`), plus `libgcc_s.so.1`,
which `libfhirant_crypto.so` needs and `/runtime` lacks, and a static
busybox for the health check's wget. The build stage fetches one Rust
target, the build machine's own Linux one, instead of the ten
`rust-toolchain.toml` lists.

## Builds (`ab.sh`, `--no-cache`, old new new old; `builds.tsv`)

| Build | Commit | Seconds | `dart build cli` step s | Image bytes |
|---|---|---|---|---|
| old1 | b847c80 | 187.8 | 151.0 | 1,533,962,944 |
| new1 | 4863725 | 158.1 | 120.8 | 171,895,045 |
| new2 | 4863725 | 180.5 | 141.7 | 171,895,048 |
| old2 | b847c80 | 173.8 | 140.0 | 1,533,962,952 |

Image 1.53 GB -> 172 MB. Build time: no difference the four builds can
show (old 173.8-187.8 s, new 158.1-180.5 s); the 16 s the nine unused
targets cost (`../rust_crypto_2026-12-03/docker_split`) is inside the
spread.

The four builds are commit 4863725. Two fixes came after them (rustup's
default homes; the health check's body to standard output, below); the
image `test_docker.sh` built from the final Dockerfile is 171,895,032
bytes (`wget_exit_codes.log`, last line).

## Checks (`probes.sh`)

- `rustup_probe.log`: a toolchain installed with one target gets the
  other nine added the first time rustup runs in the crate directory
  (rustup 1.29.3 syncs the file's `targets`), so the Dockerfile cuts the
  list in the copied file instead.
- `buildstage.log` (run on 4863725): one target installed,
  600 MB, and in `/root/.rustup`, not the `RUSTUP_HOME=/opt/rustup` the
  Dockerfile set: the hook's build does not pass it through. The
  Dockerfile now uses rustup's default homes.
- `test_docker.log`: 56 passed, 0 failed. A first run with wget's body
  sent to /dev/null failed "the health check read /health" (the test reads
  the body from Docker's health log); the body goes to standard output now.
- `wget_exit_codes.log`: busybox wget exits 1 for a refused connection,
  an HTTP error status and a timeout, 0 for /health; Docker reads 1 as
  unhealthy and 2 is reserved.
- `runtime_layout.log`: what `/runtime` holds in `dart:stable`.

Not checked: an arm64 build. The Dockerfile names the architecture by
`uname -m`, not by a fixed x86_64 path, but only x86_64 was built.

## The first CI run (PR #140): two things the local run did not show

- The server set a secret file's mode by running the `chmod` program;
  the empty-base image has none. CI's log: "Could not restrict
  /data/.bootstrap_token to its owner (chmod 600) ... ProcessException:
  No such file or directory" (`ci_docker_fail.log`). The JWT secret file
  went the same way when no `FHIRANT_JWT_SECRET` is given. Local
  `test_docker.sh` passed because nothing checked the mode. Fixed: libc
  chmod(2) through dart:ffi, and the file is restricted while still empty
  (`JwtSecret.writeOwnerOnly`). New test `jwt_secret_test.dart` "owner-only
  with no chmod program on the PATH": 664 against the old code, 600 now.
  `test_docker.sh` now checks the token file's mode and that the log has
  no "Could not restrict": 58 passed, 0 failed.
- `$restore` with clamd answered 500 in CI (4 of 56 failed), 200 here.
  With the reply and log now printed, the second CI run said why
  (`ci_docker_fail2.log`): "Creation of temporary directory failed, path
  = '/tmp' (OS Error: Permission denied)", and /tmp was 755 root.
  `COPY --chmod=1777` gave 755 in CI and 777 (no sticky bit) here; a COPY
  of a directory copies its contents into a destination made 755, so
  /tmp and /data are now each copied as an entry of a parent, with the
  mode set in the build stage. `test_docker.sh` checks /tmp is 1777:
  59 passed, 0 failed; image 171,886,987 bytes.

fhirant_server `dart test`: 1,869 passed (`server_tests.log`; a first run
hit "Disk quota exceeded" in /tmp on 15 files and was rerun with TMPDIR
on disk). `dart analyze`: no issues.
