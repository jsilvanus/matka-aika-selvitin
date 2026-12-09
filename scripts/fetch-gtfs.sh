#!/usr/bin/env bash
# Download and unpack GTFS feeds into <out_dir>, one subdirectory per feed.
# Usage: fetch-gtfs.sh <out_dir>
# Reads GTFS_PROVIDER, FINTRAFFIC_GTFS_URL, DIGITRANSIT_SUBSCRIPTION_KEY,
# DIGITRANSIT_GTFS_URLS and DIGITRANSIT_EXCLUDE_FEEDS from the environment.
set -euo pipefail

OUT_DIR="${1:?usage: fetch-gtfs.sh <out_dir>}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

log() { echo "[$(date -Iseconds)] $*"; }

mkdir -p "$OUT_DIR"
GTFS_PROVIDER="${GTFS_PROVIDER:-fintraffic}"
log "Fetching GTFS feeds (provider: $GTFS_PROVIDER)..."

case "$GTFS_PROVIDER" in
  fintraffic)
    ZIP_PATH="$WORK_DIR/fintraffic.zip"
    curl -fsSL --retry 3 --retry-delay 5 -o "$ZIP_PATH" "$FINTRAFFIC_GTFS_URL"
    mkdir -p "$OUT_DIR/finland"
    unzip -q -o "$ZIP_PATH" -d "$OUT_DIR/finland"
    if [ ! -f "$OUT_DIR/finland/stops.txt" ]; then
      echo "ERROR: stops.txt not found after unzipping Fintraffic GTFS" >&2
      exit 1
    fi
    ;;
  digitransit)
    if [ -z "${DIGITRANSIT_SUBSCRIPTION_KEY:-}" ]; then
      echo "ERROR: DIGITRANSIT_SUBSCRIPTION_KEY must be set when GTFS_PROVIDER=digitransit" >&2
      exit 1
    fi
    # Feeds that mostly serve stops abroad: Valhalla cannot connect stops that
    # fall outside the Finland OSM extract.
    EXCLUDE=" ${DIGITRANSIT_EXCLUDE_FEEDS:-Viro flixbus} "
    idx=0
    for url in $DIGITRANSIT_GTFS_URLS; do
      idx=$((idx + 1))
      feed_name="$(basename "${url%%\?*}" .zip)"
      zip_path="$WORK_DIR/digitransit_${idx}.zip"
      log "Downloading Digitransit feed: $url"
      curl -fsSL --retry 3 --retry-delay 5 \
        -H "digitransit-subscription-key: $DIGITRANSIT_SUBSCRIPTION_KEY" \
        -o "$zip_path" "$url"
      extract_dir="$WORK_DIR/extract_${idx}"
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
          if [[ "$EXCLUDE" == *" $name "* ]]; then
            log "Skipping excluded feed: $name"
            continue
          fi
          ndir="$OUT_DIR/$name"
          mkdir -p "$ndir"
          unzip -q -o "$nz" -d "$ndir"
          if [ ! -f "$ndir/stops.txt" ]; then
            echo "WARNING: stops.txt not found in $name, skipping it" >&2
            rm -rf "$ndir"
          fi
        done
      else
        feed_dir="$OUT_DIR/${feed_name:-feed_${idx}}"
        mkdir -p "$feed_dir"
        cp -a "$extract_dir"/. "$feed_dir"/
        if [ ! -f "$feed_dir/stops.txt" ]; then
          echo "ERROR: stops.txt not found in $feed_dir" >&2
          exit 1
        fi
      fi
      rm -rf "$extract_dir"
    done
    ;;
  *)
    echo "ERROR: Unsupported GTFS_PROVIDER '$GTFS_PROVIDER' (expected 'fintraffic' or 'digitransit')" >&2
    exit 1
    ;;
esac

if [ -z "$(find "$OUT_DIR" -name stops.txt -print -quit)" ]; then
  echo "ERROR: no usable GTFS feeds extracted" >&2
  exit 1
fi

log "Removing stops outside Finland (they crash Valhalla's transit connection step)..."
for d in "$OUT_DIR"/*/; do
  python3 "$SCRIPT_DIR/filter_foreign_stops.py" "$d"
done
