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

BASE_URL="${1:-https://${VALHALLA_DOMAIN}}"
TEST_DT="$(date -d 'next wednesday' +%Y-%m-%dT10:00 2>/dev/null || echo '2026-12-09T10:00')"

echo "Verifying $BASE_URL ..."

# 1. Request without Bearer token must return 401
STATUS_NO_AUTH="$(curl -s -o /dev/null -w "%{http_code}" -X POST "${BASE_URL}/isochrone" \
  -H "Content-Type: application/json" \
  -d '{"locations":[{"lat":60.17,"lon":24.94}],"costing":"auto","contours":[{"time":15}],"polygons":true}')"
if [ "$STATUS_NO_AUTH" != "401" ]; then
  echo "FAIL: Expected 401 without token, got $STATUS_NO_AUTH" >&2
  exit 1
fi
echo "PASS: Unauthenticated /isochrone returned 401"

# 2. Request with Bearer token must return 200 for all 4 costing modes
for mode in auto pedestrian bicycle; do
  BODY="$(curl -fsS -X POST "${BASE_URL}/isochrone" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${VALHALLA_BEARER_TOKEN}" \
    -d "{\"locations\":[{\"lat\":60.17,\"lon\":24.94}],\"costing\":\"${mode}\",\"contours\":[{\"time\":15}],\"polygons\":true}")"
  echo "$BODY" | grep -q '"FeatureCollection"' || {
    echo "FAIL: Mode '$mode' did not return FeatureCollection" >&2
    exit 1
  }
  echo "PASS: Mode '$mode' returned GeoJSON FeatureCollection"
done

TRANSIT_BODY="$(curl -fsS -X POST "${BASE_URL}/isochrone" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${VALHALLA_BEARER_TOKEN}" \
  -d "{\"locations\":[{\"lat\":60.17,\"lon\":24.94}],\"costing\":\"multimodal\",\"contours\":[{\"time\":30}],\"polygons\":true,\"date_time\":{\"type\":1,\"value\":\"${TEST_DT}\"}}")"
echo "$TRANSIT_BODY" | grep -q '"FeatureCollection"' || {
  echo "FAIL: Mode 'multimodal' did not return FeatureCollection" >&2
  exit 1
}
echo "PASS: Mode 'multimodal' (${TEST_DT}) returned GeoJSON FeatureCollection"

echo "All checks passed."
