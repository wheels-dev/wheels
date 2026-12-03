#!/usr/bin/env bash
# Provide the SQLite JDBC driver CI installs into Lucee Express, and fail loudly
# unless the file is exactly the pinned jar.
#
# The jar is VENDORED in this repository: the Docker images and the CI helpers
# all use tools/docker/lib/sqlite-jdbc-<version>.jar. Resolving it from the tree
# means a Maven Central 429/404 cannot red a build before any Wheels code runs
# (the flake behind #4722/#4728/#4729). There is deliberately no network
# fallback: an unknown version must be vendored deliberately, with its SHA-256
# from the upstream release, rather than reintroducing a silent download.
#
# Version note: two versions are intentional. 3.50.3.0 is the framework/Docker
# CI driver. 3.49.1.0 is what the LuCLI runtime ships (cli/lucli/resources/
# extensions/sqlite) and what the Lucee extension is built from
# (tools/lucee-extensions/sqlite/src); those two 3.49.1.0 files are differently
# packaged and have different SHA-256s, so callers pass the version and hash they
# need. Reconciling them is a deliberate CLI/extension decision, not a cleanup.
#
# Every candidate is verified against the expected SHA-256 before it is copied,
# and the destination is verified again, so a corrupted or wrong jar still fails
# loudly.
#
# Usage: bash tools/ci/fetch-sqlite-jdbc.sh [output-path [version sha256]]
#   output-path defaults to /tmp/sqlite-jdbc.jar. Without a version, it uses the
#   3.50.3.0 jar CI installs. A different version must come with its SHA-256 and
#   must already be vendored in one of the known locations.
set -euo pipefail

OUT="${1:-/tmp/sqlite-jdbc.jar}"
if [ "$#" -ge 2 ]; then
  if [ "$#" -ne 3 ] || [ -z "$2" ] || [ -z "$3" ]; then
    echo "::error::Usage: $0 [output-path [version sha256]]" >&2
    exit 2
  fi
  VERSION="$2"
  SHA256="$3"
else
  VERSION="3.50.3.0"
  # Maven Central's published sqlite-jdbc-3.50.3.0.jar.sha256.
  SHA256="a3f53a2aa15ae9425a9e793bbe9c8e5288febeb4b65ef5c1a4e80d4c2045cf08"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# Every vendored location, in preference order. The CLI extension jar and the
# Lucee-extension source jar are differently packaged, so the SHA-256 check (not
# the filename) decides which one is the right bytes for the requested version.
CANDIDATES=(
  "$REPO_ROOT/tools/docker/lib/sqlite-jdbc-${VERSION}.jar"
  "$REPO_ROOT/tools/docker/adobe2021/lib/sqlite-jdbc-${VERSION}.jar"
  "$REPO_ROOT/tools/docker/adobe2023/lib/sqlite-jdbc-${VERSION}.jar"
  "$REPO_ROOT/tools/docker/adobe2025/lib/sqlite-jdbc-${VERSION}.jar"
  "$REPO_ROOT/cli/lucli/resources/extensions/sqlite/org.xerial.sqlite-jdbc-${VERSION}.jar"
  "$REPO_ROOT/tools/lucee-extensions/sqlite/src/sqlite-jdbc-${VERSION}.jar"
)

SRC=""
CHECKED=""
for candidate in "${CANDIDATES[@]}"; do
  [ -f "$candidate" ] || continue
  CHECKED="${CHECKED}${CHECKED:+, }${candidate#"$REPO_ROOT/"}"
  actual="$(sha256_of "$candidate")"
  if [ "$actual" = "$SHA256" ]; then
    SRC="$candidate"
    break
  fi
  echo "Vendored candidate ${candidate} has sha256 ${actual}, expected ${SHA256}; continuing." >&2
done

if [ -z "$SRC" ]; then
  echo "::error::No vendored sqlite-jdbc ${VERSION} with sha256 ${SHA256} found under tools/docker/lib, tools/docker/adobe*/lib, cli/lucli/resources/extensions/sqlite, or tools/lucee-extensions/sqlite/src. Vendor the jar (and its upstream SHA-256) instead of downloading it at build time." >&2
  if [ -n "$CHECKED" ]; then
    echo "Candidates checked: ${CHECKED}" >&2
  fi
  exit 1
fi

mkdir -p "$(dirname "$OUT")"
if [ "$SRC" != "$OUT" ]; then
  cp "$SRC" "$OUT"
fi
actual="$(sha256_of "$OUT")"
if [ "$actual" != "$SHA256" ]; then
  echo "::error::Copied sqlite-jdbc ${VERSION} to ${OUT} but its sha256 is ${actual}, expected ${SHA256}" >&2
  exit 1
fi
echo "sqlite-jdbc ${VERSION} resolved from the tree and verified (sha256 ${SHA256}): ${SRC} -> ${OUT}"
