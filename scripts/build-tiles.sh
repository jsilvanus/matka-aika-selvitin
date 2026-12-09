#!/usr/bin/env bash
# Download OSM + GTFS, build Valhalla tiles (with transit) in a temporary
# container, and check auto + multimodal isochrones against the result.
# Usage: build-tiles.sh <staging_dir>
# Leaves <staging_dir>/custom_files with valhalla_tiles.tar, valhalla.json,
# admins.sqlite, timezones.sqlite and default_speeds.json.
# Reads OSM_PBF_URL and the GTFS_* / DIGITRANSIT_* variables (see .env.example).
set -euo pipefail

STAGING_DIR="${1:?usage: build-tiles.sh <staging_dir>}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAGING_CONTAINER="${STAGING_CONTAINER:-valhalla-staging}"
STAGING_PORT="${STAGING_PORT:-8003}"
VALHALLA_IMAGE="${VALHALLA_IMAGE:-ghcr.io/valhalla/valhalla-scripted:3.9.3}"
# Peak RAM is ~9 GB with 2 threads on Finland + all Digitransit feeds;
# 8 threads ran out of memory on a 24 GB machine.
BUILD_THREADS="${BUILD_THREADS:-2}"
MAX_WAIT_SECONDS="${MAX_WAIT_SECONDS:-10800}"
OSM_PBF_URL="${OSM_PBF_URL:-https://download.geofabrik.de/europe/finland-latest.osm.pbf}"

log() { echo "[$(date -Iseconds)] $*"; }

for cmd in docker curl unzip python3; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: Required command '$cmd' not found" >&2; exit 1; }
done

cleanup() { docker rm -f "$STAGING_CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup EXIT

log "Preparing staging directory $STAGING_DIR..."
rm -rf "$STAGING_DIR"
mkdir -p "$STAGING_DIR/custom_files" "$STAGING_DIR/gtfs_feeds"

log "Downloading OSM PBF from $OSM_PBF_URL..."
curl -fsSL --retry 3 --retry-delay 5 -o "$STAGING_DIR/custom_files/finland-latest.osm.pbf" "$OSM_PBF_URL"

"$SCRIPT_DIR/fetch-gtfs.sh" "$STAGING_DIR/gtfs_feeds"

log "Starting Valhalla build container ($VALHALLA_IMAGE, $BUILD_THREADS threads)..."
docker rm -f "$STAGING_CONTAINER" >/dev/null 2>&1 || true
docker run -d \
  --name "$STAGING_CONTAINER" \
  -p "127.0.0.1:${STAGING_PORT}:8002" \
  -e server_threads="$BUILD_THREADS" \
  -e build_transit=True \
  -e build_time_zones=True \
  -e build_tar=True \
  -e serve_tiles=True \
  -e force_rebuild=True \
  -v "$STAGING_DIR/custom_files:/custom_files" \
  -v "$STAGING_DIR/gtfs_feeds:/gtfs_feeds" \
  "$VALHALLA_IMAGE" >/dev/null

log "Waiting for the build to finish and serve /status (timeout: ${MAX_WAIT_SECONDS}s)..."
elapsed=0
while ! curl -fsS "http://127.0.0.1:${STAGING_PORT}/status" >/dev/null 2>&1; do
  if [ "$(docker inspect -f '{{.State.Running}}' "$STAGING_CONTAINER" 2>/dev/null)" != "true" ]; then
    echo "ERROR: Build container exited unexpectedly. Last 50 log lines:" >&2
    docker logs --tail 50 "$STAGING_CONTAINER" >&2 || true
    exit 1
  fi
  if [ "$elapsed" -ge "$MAX_WAIT_SECONDS" ]; then
    echo "ERROR: Timed out waiting for Valhalla after ${MAX_WAIT_SECONDS}s" >&2
    docker logs --tail 50 "$STAGING_CONTAINER" >&2 || true
    exit 1
  fi
  sleep 30
  elapsed=$((elapsed + 30))
done
log "Build finished after ~${elapsed}s."

if grep -q "No transit tiles found" < <(docker logs "$STAGING_CONTAINER" 2>&1); then
  echo "ERROR: Tiles were built without transit" >&2
  exit 1
fi
if [ ! -s "$STAGING_DIR/custom_files/valhalla_tiles.tar" ]; then
  echo "ERROR: valhalla_tiles.tar missing or empty" >&2
  exit 1
fi

log "Verifying isochrones and a transit route..."
TEST_DT="$(date -d 'next wednesday' +%Y-%m-%dT10:00)"
api() {
  curl -fsS -X POST "http://127.0.0.1:${STAGING_PORT}/$1" -H "Content-Type: application/json" -d "$2"
}
res="$(api isochrone '{"locations":[{"lat":60.17,"lon":24.94}],"costing":"auto","contours":[{"time":15}],"polygons":true}')"
[[ "$res" == *'"FeatureCollection"'* ]] || { echo "ERROR: auto isochrone check failed" >&2; exit 1; }
res="$(api isochrone "{\"locations\":[{\"lat\":60.17,\"lon\":24.94}],\"costing\":\"multimodal\",\"contours\":[{\"time\":30}],\"polygons\":true,\"date_time\":{\"type\":1,\"value\":\"${TEST_DT}\"}}")"
[[ "$res" == *'"FeatureCollection"'* ]] || { echo "ERROR: multimodal isochrone check failed" >&2; exit 1; }
# Riihimaki -> Helsinki must use at least one transit leg.
res="$(api route "{\"locations\":[{\"lat\":60.7377,\"lon\":24.7717},{\"lat\":60.1719,\"lon\":24.9414}],\"costing\":\"multimodal\",\"date_time\":{\"type\":1,\"value\":\"${TEST_DT}\"}}")"
[[ "$res" == *'"transit_info"'* ]] || { echo "ERROR: transit route check failed (no transit legs)" >&2; exit 1; }

log "Build verified."
docker rm -f "$STAGING_CONTAINER" >/dev/null
