# Dockerfile for FHIRant Server
#
#   cd /path/to/fhirant && docker build -t fhirant .
#
# The build context is this repository. It used to have to be the parent
# directory, because fhirant_server depended on cicada by a path that left the
# repo; cicada is a git dependency now, so `pub get` fetches it at the commit
# the lock file names and nothing outside this repo is copied in.

FROM dart:stable AS build

# The sqlite3 build hook compiles SQLite from the sqlite3mc source
# (SQLite3 Multiple Ciphers — SQLCipher-compatible encryption), which
# needs a C toolchain. git is needed to fetch the cicada dependency.
#
# libc6, ca-certificates and libgcc-s1 are what the runtime stage ships
# (see below), so they are brought up to Debian's latest security update
# here: on 2026-12-12 dart:stable still had libc6 2.41-12+deb13u5, a version
# Debian Security Advisory DSA-6693-1 replaces with deb13u6.
RUN apt-get update && \
    apt-get install -y --no-install-recommends clang curl git && \
    apt-get install -y --only-upgrade libc6 ca-certificates libgcc-s1 && \
    rm -rf /var/lib/apt/lists/*

# fhirant_crypto (Argon2id, AES-256-GCM) is a Rust crate its build hook
# compiles: rustup, with no toolchain of its own; the hook's first cargo
# call installs the one packages/fhirant_crypto/rust/rust-toolchain.toml
# pins, as on a developer's machine and in CI. rustup's default homes,
# /root/.rustup and /root/.cargo: the hook's build does not pass
# RUSTUP_HOME through, so a toolchain set elsewhere was fetched into
# /root/.rustup anyway (2026-12-05, tool/docker_slim_2026-12-05).
ENV PATH=/root/.cargo/bin:$PATH
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | \
    sh -s -- -y --profile minimal --default-toolchain none --no-modify-path

WORKDIR /app

COPY packages/fhirant_crypto/ /app/packages/fhirant_crypto/
COPY packages/fhirant_logging/ /app/packages/fhirant_logging/
COPY packages/fhirant_db/ /app/packages/fhirant_db/
COPY packages/fhirant_server/ /app/packages/fhirant_server/

# rust-toolchain.toml lists the ten platforms the app ships on, and rustup
# fetches every target it lists (1.9 GB, 28.5 s; this machine's target
# alone is 600 MB, 12.9 s; tool/rust_crypto_2026-12-03/docker_split). The
# image runs on one: the build machine's own Linux target, so the list is
# cut to that one here. The channel line is left as it is.
RUN t="$(uname -m)-unknown-linux-gnu" && \
    sed -i '/^targets = \[/,/^\]/c targets = ["'"$t"'"]' \
      /app/packages/fhirant_crypto/rust/rust-toolchain.toml && \
    grep -q "^targets = \[\"$t\"\]$" \
      /app/packages/fhirant_crypto/rust/rust-toolchain.toml

RUN cd /app/packages/fhirant_server && dart pub get

# Compile to a native bundle (dart build cli runs the sqlite3mc build hook
# and places libsqlite3mc.so next to the executable; `dart compile exe`
# does not support build hooks)
RUN cd /app/packages/fhirant_server && \
    dart build cli -o /app/out

# The runtime stage below starts empty and has no shell, so what it needs
# is put together here. /runtime is the Dart image's minimal set for a
# compiled Dart program (glibc, the loader, DNS lookup, CA certificates);
# libfhirant_crypto.so also needs libgcc_s (Rust's unwinder), which that
# set leaves out. /empty/data and /empty/tmp become /data and /tmp, each
# copied as an entry of its parent so that its own mode comes along: a
# COPY of a directory copies what is in it, and the destination directory
# is made 755. `COPY --chmod=1777 /empty/tmp /tmp` gave 777 on this
# machine's Docker (no sticky bit) and 755 in CI, where the server's user
# could not write /tmp and every $restore was 500 (PR #140).
#
# The Debian packages those files come from (libc6 and ca-certificates in
# /runtime, checked with dpkg -S on 2026-12-12, plus libgcc-s1) are recorded
# in /var/lib/dpkg/status.d, one file each, with /etc/os-release, as
# distroless images do, so a vulnerability scanner of the image can see
# which Debian release and versions they are. Without them OSV-Scanner found
# no package in the image at all (2026-12-12).
#
# /runtime was copied when the Dart image was built, so after the upgrade
# above its libraries are copied again from the system, the CA bundle is
# rebuilt and copied, and the certificates directory is replaced whole (an
# update may add or drop certificates). nsswitch.conf is no package's.
RUN a="$(uname -m)-linux-gnu" && \
    update-ca-certificates > /dev/null && \
    cd /runtime && \
    find lib lib64 \( -type f -o -type l \) | \
      while read -r f; do cp -L "/$f" "/runtime/$f" || exit 1; done && \
    cd / && \
    cp -L /etc/ssl/certs/ca-certificates.crt /runtime/etc/ssl/certs/ && \
    rm -rf /runtime/usr/share/ca-certificates && \
    cp -r /usr/share/ca-certificates /runtime/usr/share/ && \
    cp "/lib/$a/libgcc_s.so.1" "/runtime/lib/$a/" && \
    mkdir -p /runtime/var/lib/dpkg/status.d && \
    for p in libc6 ca-certificates libgcc-s1; do \
      dpkg-query -s "$p" > "/runtime/var/lib/dpkg/status.d/$p" || exit 1; \
    done && \
    cp /etc/os-release /runtime/etc/os-release && \
    mkdir -p /empty/data/data /empty/tmp/tmp && \
    chmod 1777 /empty/tmp/tmp

# A static busybox for the health check's wget, the only program the
# runtime stage has besides the server.
FROM busybox:musl AS healthcheck

# --- Runtime stage ---
# Empty base: 1.53 GB with dart:stable (the whole SDK, which a compiled
# server never runs) down to 172 MB, measured 2026-12-04
# (tool/rust_crypto_2026-12-03/docker_split/slim_trial.log).
FROM scratch

COPY --from=build /runtime/ /

# bundle/ contains bin/server plus lib/libsqlite3mc.so and
# lib/libfhirant_crypto.so, which the executable resolves relative to itself.
# The process runs as an unprivileged user that owns /app and the data
# volume (it used to run as root, REVIEW-2026-09-08 row 48). --chown on the
# copy rather than a later chown, which wrote every file a second time.
COPY --from=build --chown=1000:1000 /app/out/bundle/ /app/
COPY --from=build --chown=1000:1000 /app/packages/fhirant_server/assets/fhir_spec/ /app/fhir_spec/
COPY --from=build --chown=1000:1000 /app/packages/fhirant_server/assets/terminology_fixtures/ /app/terminology_fixtures/
COPY --from=build --chown=1000:1000 /empty/data/ /
COPY --from=build /empty/tmp/ /
COPY --from=healthcheck /bin/busybox /bin/busybox
USER 1000:1000

EXPOSE 8080

# Asks the RUNNING server at the public /health route: over HTTP when a
# --trusted-proxy ends TLS in front of it (docker-compose.yml), else over
# HTTPS (--https); the server starts no other way (cli/options.dart
# transportRefusal). The certificate is not checked: this is the container
# asking itself on localhost whether it answers, and sends nothing. It ran
# `server --help`, which starts a second binary and asks nothing of this
# one (REVIEW-2026-09-17 S5). The Dockerfile reference (buildkit
# frontend/dockerfile/docs/reference.md, HEALTHCHECK, read whole
# 2026-09-19, verbatim): "0: success - the container is healthy and ready
# for use", "1: unhealthy - the container isn't working correctly", "2:
# reserved - don't use this exit code". busybox wget exits 1 on any
# failure (refused, timed out, an HTTP error status), and busybox's sh
# returns the last command's status, so the second try's 1 is the answer.
# busybox:musl's wget speaks TLS (checked 2026-12-09 against example.com). The body goes to standard output, which
# Docker keeps in the health log; test_docker.sh reads it there.
# start-period: a first boot loads the FHIR specification before the
# server listens, 31 s measured 2026-10-18 (REVIEW-2026-10-17 finding 20);
# 90 s keeps a slower host's first boot from counting as failures.
HEALTHCHECK --interval=30s --timeout=5s --start-period=90s \
  CMD ["/bin/busybox", "sh", "-c", "/bin/busybox wget -q -O - http://localhost:8080/health || /bin/busybox wget -q --no-check-certificate -O - https://localhost:8080/health"]

# Refuses to start until given --https with --cert-path and --key-path, or
# --trusted-proxy naming the reverse proxy that ends TLS in front of it:
# docker-compose.yml passes the second.
CMD ["/app/bin/server", "--port", "8080", "--db-path", "/data"]
