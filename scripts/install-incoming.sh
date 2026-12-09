#!/usr/bin/env bash
# Install the newest complete tile upload from the incoming directory.
# The GitHub workflow uploads each build into <INCOMING_DIR>/tiles-<run>/ and
# writes a READY marker last; this script (run by systemd path unit or cron)
# installs the newest ready upload with install-tiles.sh and removes it.
# Usage: install-incoming.sh [incoming_dir]   (default /opt/matka/incoming-tiles)
set -euo pipefail

INCOMING_DIR="${1:-${INCOMING_DIR:-/opt/matka/incoming-tiles}}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

exec 9>"$PROJECT_DIR/.update.lock"
if ! flock -n 9; then
  echo "Another update is already running. Exiting."
  exit 0
fi

log() { echo "[$(date -Iseconds)] $*"; }

# Upload dirs are named tiles-<github run id>; run ids increase over time.
latest=""
while IFS= read -r d; do
  [ -e "$d/READY" ] && latest="$d"
done < <(find "$INCOMING_DIR" -mindepth 1 -maxdepth 1 -type d -name 'tiles-*' | sort -V)

if [ -z "$latest" ]; then
  log "No ready upload in $INCOMING_DIR."
  exit 0
fi

log "Installing $latest..."
rm -f "$latest/READY"
status=0
"$SCRIPT_DIR/install-tiles.sh" "$latest" || status=$?

# Remove this upload and any older ones; keep uploads that are still arriving
# (no READY yet) if they are newer than the one just handled.
while IFS= read -r d; do
  rm -rf "$d"
  [ "$d" = "$latest" ] && break
done < <(find "$INCOMING_DIR" -mindepth 1 -maxdepth 1 -type d -name 'tiles-*' | sort -V)

exit "$status"
