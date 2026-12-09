#!/usr/bin/env bash
# Rebuild tiles on this server and swap them in (needs ~10 GB RAM free).
# Servers that can't build should use the GitHub workflow, which builds the
# tiles and runs install-tiles.sh here instead.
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

"$SCRIPT_DIR/build-tiles.sh" "$STAGING_DIR"

# Only the serving files are installed; the PBF and transit_tiles stay behind.
INSTALL_DIR="$STAGING_DIR/install"
mkdir -p "$INSTALL_DIR"
for f in valhalla_tiles.tar valhalla.json admins.sqlite timezones.sqlite default_speeds.json; do
  [ -f "$STAGING_DIR/custom_files/$f" ] && mv "$STAGING_DIR/custom_files/$f" "$INSTALL_DIR/"
done

"$SCRIPT_DIR/install-tiles.sh" "$INSTALL_DIR"

rm -rf "$STAGING_DIR"
echo "[$(date -Iseconds)] Valhalla update completed successfully."
