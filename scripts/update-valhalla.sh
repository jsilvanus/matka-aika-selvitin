#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

if [ ! -f .env ]; then
  echo "ERROR: .env not found in $PROJECT_DIR" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1091
source .env
set +a

LOCK_FILE="$PROJECT_DIR/.update.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "Another update is already running. Exiting."
  exit 0
fi

STAGING_DIR="${STAGING_DIR:-$PROJECT_DIR/staging}"
STAGING_CONTAINER="valhalla-staging"
STAGING_PORT="8003"
VALHALLA_IMAGE="ghcr.io/gis-ops/docker-valhalla/valhalla:latest"
MAX_WAIT_SECONDS="${MAX_WAIT_SECONDS:-3600}"

cleanup() {
  docker rm -f "$STAGING_CONTAINER" >/dev/null 2>&1 || true
}
trap cleanup EXIT

log() {
  echo "[$(date -Iseconds)] $*"
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "ERROR: Required command '$1' not found" >&2
    exit 1
  fi
}

require_cmd docker
require_cmd curl
require_cmd unzip

log "Preparing staging directory..."
rm -rf "$STAGING_DIR"
mkdir -p "$STAGING_DIR/custom_files" "$STAGING_DIR/gtfs_feeds" "$STAGING_DIR/downloads"

log "Downloading OSM PBF from $OSM_PBF_URL..."
curl -fsSL --retry 3 --retry-delay 5 -o "$STAGING_DIR/custom_files/finland-latest.osm.pbf" "$OSM_PBF_URL"

GTFS_PROVIDER="${GTFS_PROVIDER:-fintraffic}"
log "Fetching GTFS feeds (provider: $GTFS_PROVIDER)..."

case "$GTFS_PROVIDER" in
  fintraffic)
    ZIP_PATH="$STAGING_DIR/downloads/fintraffic.zip"
    curl -fsSL --retry 3 --retry-delay 5 -o "$ZIP_PATH" "$FINTRAFFIC_GTFS_URL"
    mkdir -p "$STAGING_DIR/gtfs_feeds/finland"
    unzip -q -o "$ZIP_PATH" -d "$STAGING_DIR/gtfs_feeds/finland"
    if [ ! -f "$STAGING_DIR/gtfs_feeds/finland/stops.txt" ]; then
      echo "ERROR: stops.txt not found after unzipping Fintraffic GTFS" >&2
      exit 1
    fi
    ;;
  digitransit)
    if [ -z "${DIGITRANSIT_SUBSCRIPTION_KEY:-}" ]; then
      echo "ERROR: DIGITRANSIT_SUBSCRIPTION_KEY must be set when GTFS_PROVIDER=digitransit" >&2
      exit 1
    fi
    idx=0
    for url in $DIGITRANSIT_GTFS_URLS; do
      idx=$((idx + 1))
      feed_name="$(basename "${url%%\?*}" .zip)"
      feed_dir="$STAGING_DIR/gtfs_feeds/${feed_name:-feed_${idx}}"
      zip_path="$STAGING_DIR/downloads/digitransit_${idx}.zip"
      log "Downloading Digitransit feed: $url"
      curl -fsSL --retry 3 --retry-delay 5 \
        -H "digitransit-subscription-key: $DIGITRANSIT_SUBSCRIPTION_KEY" \
        -o "$zip_path" "$url"
      extract_dir="$STAGING_DIR/downloads/extract_${idx}"
      rm -rf "$extract_dir"
      mkdir -p "$extract_dir"
      # Skip the bundled OSM PBF (we download it separately) to save disk.
      unzip -q -o "$zip_path" -d "$extract_dir" -x '*.pbf'
      rm -f "$zip_path"
      mapfile -t nested < <(find "$extract_dir" -type f -name '*-gtfs.zip' | sort)
      if [ "${#nested[@]}" -gt 0 ]; then
        # Digitransit router bundles (e.g. router-finland.zip) contain one
        # GTFS zip per operator/region; unpack each into its own feed dir.
        for nz in "${nested[@]}"; do
          name="$(basename "$nz" -gtfs.zip)"
          if [[ " ${DIGITRANSIT_EXCLUDE_FEEDS:-Viro} " == *" $name "* ]]; then
            log "Skipping excluded feed: $name"
            continue
          fi
          ndir="$STAGING_DIR/gtfs_feeds/$name"
          mkdir -p "$ndir"
          unzip -q -o "$nz" -d "$ndir"
          if [ ! -f "$ndir/stops.txt" ]; then
            echo "WARNING: stops.txt not found in $name, skipping it" >&2
            rm -rf "$ndir"
          fi
        done
      else
        mkdir -p "$feed_dir"
        cp -a "$extract_dir"/. "$feed_dir"/
        if [ ! -f "$feed_dir/stops.txt" ]; then
          echo "ERROR: stops.txt not found in $feed_dir" >&2
          exit 1
        fi
      fi
      rm -rf "$extract_dir"
    done
    if ! find "$STAGING_DIR/gtfs_feeds" -name stops.txt | grep -q .; then
      echo "ERROR: no usable GTFS feeds extracted" >&2
      exit 1
    fi
    ;;
  *)
    echo "ERROR: Unsupported GTFS_PROVIDER '$GTFS_PROVIDER' (expected 'fintraffic' or 'digitransit')" >&2
    exit 1
    ;;
esac

log "Starting staging Valhalla build container..."
docker rm -f "$STAGING_CONTAINER" >/dev/null 2>&1 || true
docker run -d \
  --name "$STAGING_CONTAINER" \
  -p "127.0.0.1:${STAGING_PORT}:8002" \
  -e build_transit=True \
  -e build_time_zones=True \
  -e build_tar=True \
  -e serve_tiles=True \
  -e force_rebuild=True \
  -v "$STAGING_DIR/custom_files:/custom_files" \
  -v "$STAGING_DIR/gtfs_feeds:/gtfs_feeds" \
  "$VALHALLA_IMAGE" >/dev/null

log "Waiting for staging build to complete and serve /status (timeout: ${MAX_WAIT_SECONDS}s)..."
elapsed=0
while true; do
  if ! docker ps --format '{{.Names}}' | grep -qx "$STAGING_CONTAINER"; then
    echo "ERROR: Staging container exited unexpectedly. Last 50 log lines:" >&2
    docker logs --tail 50 "$STAGING_CONTAINER" >&2 || true
    exit 1
  fi
  if curl -fsS "http://127.0.0.1:${STAGING_PORT}/status" >/dev/null 2>&1; then
    break
  fi
  if [ "$elapsed" -ge "$MAX_WAIT_SECONDS" ]; then
    echo "ERROR: Timed out waiting for staging Valhalla after ${MAX_WAIT_SECONDS}s" >&2
    docker logs --tail 50 "$STAGING_CONTAINER" >&2 || true
    exit 1
  fi
  sleep 10
  elapsed=$((elapsed + 10))
done

if [ ! -s "$STAGING_DIR/custom_files/valhalla_tiles.tar" ]; then
  echo "ERROR: valhalla_tiles.tar missing or empty in staging" >&2
  exit 1
fi

log "Verifying staging isochrone queries (auto & multimodal)..."
TEST_DT="$(date -d 'next wednesday' +%Y-%m-%dT10:00)"

AUTO_RES="$(curl -fsS -X POST "http://127.0.0.1:${STAGING_PORT}/isochrone" \
  -H "Content-Type: application/json" \
  -d '{"locations":[{"lat":60.17,"lon":24.94}],"costing":"auto","contours":[{"time":15}],"polygons":true}')"
echo "$AUTO_RES" | grep -q '"FeatureCollection"' || {
  echo "ERROR: Staging auto isochrone check failed" >&2
  exit 1
}

TRANSIT_RES="$(curl -fsS -X POST "http://127.0.0.1:${STAGING_PORT}/isochrone" \
  -H "Content-Type: application/json" \
  -d "{\"locations\":[{\"lat\":60.17,\"lon\":24.94}],\"costing\":\"multimodal\",\"contours\":[{\"time\":30}],\"polygons\":true,\"date_time\":{\"type\":1,\"value\":\"${TEST_DT}\"}}")"
echo "$TRANSIT_RES" | grep -q '"FeatureCollection"' || {
  echo "ERROR: Staging multimodal isochrone check failed" >&2
  exit 1
}

log "Staging build verified. Stopping staging container..."
docker rm -f "$STAGING_CONTAINER" >/dev/null

log "Swapping tile directories into live service..."
docker compose stop valhalla || true

rm -rf "$PROJECT_DIR/custom_files.old" "$PROJECT_DIR/gtfs_feeds.old"
[ -d "$PROJECT_DIR/custom_files" ] && mv "$PROJECT_DIR/custom_files" "$PROJECT_DIR/custom_files.old"
[ -d "$PROJECT_DIR/gtfs_feeds" ] && mv "$PROJECT_DIR/gtfs_feeds" "$PROJECT_DIR/gtfs_feeds.old"

mv "$STAGING_DIR/custom_files" "$PROJECT_DIR/custom_files"
mv "$STAGING_DIR/gtfs_feeds" "$PROJECT_DIR/gtfs_feeds"

log "Starting live Valhalla stack..."
docker compose up -d

log "Waiting for live Valhalla /status..."
for _ in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:8002/status" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

if ! curl -fsS "http://127.0.0.1:8002/status" >/dev/null 2>&1; then
  echo "ERROR: Live Valhalla did not become healthy after swap" >&2
  exit 1
fi

log "Pruning old backup and staging files..."
rm -rf "$PROJECT_DIR/custom_files.old" "$PROJECT_DIR/gtfs_feeds.old" "$STAGING_DIR"

log "Valhalla update completed successfully."
