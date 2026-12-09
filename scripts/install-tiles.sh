#!/usr/bin/env bash
# Swap prebuilt tiles into the live service (for servers that can't build).
# Usage: install-tiles.sh <dir>
# <dir> must hold valhalla_tiles.tar, valhalla.json, admins.sqlite and
# timezones.sqlite (as produced by build-tiles.sh or the GitHub workflow).
# The old custom_files is kept as custom_files.old and restored on failure.
set -euo pipefail

SRC_DIR="${1:?usage: install-tiles.sh <dir>}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

log() { echo "[$(date -Iseconds)] $*"; }

for f in valhalla_tiles.tar valhalla.json admins.sqlite timezones.sqlite; do
  [ -s "$SRC_DIR/$f" ] || { echo "ERROR: $SRC_DIR/$f missing or empty" >&2; exit 1; }
done
if [ -f "$SRC_DIR/SHA256SUMS" ]; then
  log "Checking checksums..."
  (cd "$SRC_DIR" && sha256sum -c --quiet SHA256SUMS)
fi

wait_healthy() {
  for _ in $(seq 1 60); do
    curl -fsS "http://127.0.0.1:8002/status" >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

log "Stopping Valhalla and swapping tiles..."
docker compose stop valhalla || true
rm -rf custom_files.old
[ -d custom_files ] && mv custom_files custom_files.old
mkdir -p custom_files
cp -a "$SRC_DIR"/. custom_files/
rm -f custom_files/SHA256SUMS

log "Starting Valhalla..."
docker compose up -d
if ! wait_healthy; then
  echo "ERROR: Valhalla did not become healthy, restoring previous tiles" >&2
  docker compose stop valhalla || true
  rm -rf custom_files
  [ -d custom_files.old ] && mv custom_files.old custom_files
  docker compose up -d
  exit 1
fi

rm -rf custom_files.old
log "Tiles installed."
