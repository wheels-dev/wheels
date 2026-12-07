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
# CI driver. The CLI-staged 3.49.1.x extension (cli/lucli/resources/extensions/
# sqlite) and the Lucee extension source (tools/lucee-extensions/sqlite/src) are
# differently packaged and have different SHA-256s, so callers pass the version
# and hash they need. Reconciling them is a deliberate CLI/extension decision,
# not a cleanup; the exact hashes live in the callers below.
#
# The destination is never written directly: the jar is copied to a temporary
# file in the destination directory, verified against the expected SHA-256
# there, and only then renamed into place. A failure removes the temporary file
# AND any previously existing destination, so no caller can later mistake a
# stale or partial jar for a verified one. (Callers must still not treat "a file
# exists" as proof; they re-run this script instead.)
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
  if ! actual="$(sha256_of "$candidate" 2>/dev/null)"; then
    echo "Vendored candidate ${candidate} is unreadable; continuing." >&2
    continue
  fi
  if [ "$actual" = "$SHA256" ]; then
    SRC="$candidate"
    break
  fi
  echo "Vendored candidate ${candidate} has sha256 ${actual}, expected ${SHA256}; continuing." >&2
done

# A failed verification must never leave anything a caller could mistake for a
# good jar: remove the destination as well as the temporary file. (A stale file
# that callers skip because it exists is the failure mode this prevents.)
discard_destination() {
  rm -f "$OUT" 2>/dev/null || true
}

if [ -z "$SRC" ]; then
  discard_destination
  echo "::error::No vendored sqlite-jdbc ${VERSION} with sha256 ${SHA256} found under tools/docker/lib, tools/docker/adobe*/lib, cli/lucli/resources/extensions/sqlite, or tools/lucee-extensions/sqlite/src. Vendor the jar (and its upstream SHA-256) instead of downloading it at build time." >&2
  if [ -n "$CHECKED" ]; then
    echo "Candidates checked: ${CHECKED}" >&2
  fi
  exit 1
fi

OUT_DIR="$(dirname "$OUT")"
mkdir -p "$OUT_DIR"

# Nothing is written to $OUT directly. The staged file lives in the same
# directory so the final mv is an atomic rename on one filesystem.
if [ "$SRC" = "$OUT" ]; then
  # The caller asked for the vendored file itself; it was just verified above.
  echo "sqlite-jdbc ${VERSION} already in place and verified (sha256 ${SHA256}): ${OUT}"
  exit 0
fi

STAGE="$(mktemp "${OUT}.verify.XXXXXX")" || {
  discard_destination
  echo "::error::Could not create a staging file next to ${OUT}; refusing to leave an unverified jar there." >&2
  exit 1
}
cleanup_stage() {
  rm -f "$STAGE" 2>/dev/null || true
}
trap cleanup_stage EXIT
trap 'cleanup_stage; exit 143' TERM INT

if ! cp "$SRC" "$STAGE"; then
  cleanup_stage
  discard_destination
  echo "::error::Could not copy sqlite-jdbc ${VERSION} from ${SRC} to the staging file next to ${OUT}; destination cleared." >&2
  exit 1
fi

actual="$(sha256_of "$STAGE" 2>/dev/null || true)"
if [ "$actual" != "$SHA256" ]; then
  cleanup_stage
  discard_destination
  echo "::error::Staged sqlite-jdbc ${VERSION} has sha256 ${actual}, expected ${SHA256}; destination ${OUT} cleared." >&2
  exit 1
fi

if ! mv -f "$STAGE" "$OUT"; then
  cleanup_stage
  discard_destination
  echo "::error::Could not move the verified sqlite-jdbc ${VERSION} into ${OUT}; destination cleared." >&2
  exit 1
fi
trap - EXIT

actual="$(sha256_of "$OUT" 2>/dev/null || true)"
if [ "$actual" != "$SHA256" ]; then
  discard_destination
  echo "::error::sqlite-jdbc ${VERSION} at ${OUT} has sha256 ${actual} after the move, expected ${SHA256}; destination cleared." >&2
  exit 1
fi
echo "sqlite-jdbc ${VERSION} resolved from the tree and verified (sha256 ${SHA256}): ${SRC} -> ${OUT}"
