# Sourced by tool/osv_check.sh and tool/osv_image_check.sh. Defines
# osv_scanner_bin DIR: downloads OSV-Scanner (pinned version, checked
# against its pinned SHA-256 from the release's osv-scanner_SHA256SUMS)
# into DIR once and prints its path.
OSV_VERSION=2.7.1
OSV_SHA256=fb7dab19a8bd9bbe5c3189f09d4b7ee1820c9553a23bac202648a56efd2f6ee8

osv_scanner_bin() {
  local bin=$1/osv-scanner-$OSV_VERSION
  mkdir -p "$1"
  if ! echo "$OSV_SHA256  $bin" | sha256sum -c --status > /dev/null 2>&1; then
    curl -sSfL -o "$bin.part" \
      "https://github.com/google/osv-scanner/releases/download/v$OSV_VERSION/osv-scanner_linux_amd64" ||
      { echo "FAIL: could not download OSV-Scanner $OSV_VERSION" >&2; return 2; }
    if ! echo "$OSV_SHA256  $bin.part" | sha256sum -c --status > /dev/null 2>&1; then
      echo "FAIL: OSV-Scanner download does not match its pinned SHA-256" >&2
      return 2
    fi
    mv "$bin.part" "$bin"
    chmod +x "$bin"
  fi
  echo "$bin"
}
