#!/usr/bin/env bash
# Builds the server image four times with no cache, old, new, new, old:
# old = main b847c80 (dart:stable runtime, ten Rust targets), new = the
# empty-base Dockerfile. One line per build appended to builds.tsv
# (label, commit, seconds, image bytes) by docker_build.sh; logs beside it.
#   ab.sh <worktree-root with old/ and new/>
set -u
here=$(cd "$(dirname "$0")" && pwd)
build=$here/../rust_crypto_2026-12-03/docker_build.sh
for label in old1 new1 new2 old2; do
  bash "$build" "$label" "$1/${label%?}" "$here/builds"
done
echo "all done"
