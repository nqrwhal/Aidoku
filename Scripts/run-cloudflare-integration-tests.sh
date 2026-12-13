#!/usr/bin/env bash
# Runs opt-in live Cloudflare tests in the iOS Simulator using local fixtures.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export CF_RESULTS_FILE="${CF_RESULTS_FILE:-${TMPDIR:-/tmp}/aidoku-matrix-results.log}"
: > "$CF_RESULTS_FILE"
python3 "$ROOT/AidokuTests/CloudflareFixtures/serve.py" &
FIXTURE_PID=$!
trap 'kill "$FIXTURE_PID" 2>/dev/null || true' EXIT

: "${CF_SIMULATOR:=platform=iOS Simulator,name=iPhone 18 Pro Max}"
DEVICE_UDID="$(xcrun simctl list devices | grep 'iPhone 18 Pro Max' | head -1 | sed -n 's/.*(\([0-9A-Fa-f-]\{36\}\)).*/\1/p')"
if [[ -z "$DEVICE_UDID" ]]; then
  echo "No matching simulator found; set CF_SIMULATOR_UDID" >&2
  exit 1
fi
DEVICE_UDID="${CF_SIMULATOR_UDID:-$DEVICE_UDID}"
xcrun simctl boot "$DEVICE_UDID" >/dev/null 2>&1 || true
xcrun simctl spawn "$DEVICE_UDID" defaults write app.aidoku.Aidoku cloudflare.liveIntegrationTests -bool true
if [[ "${CF_MATRIX_FORCE_TRANSPORT:-0}" == "1" ]]; then
  xcrun simctl spawn "$DEVICE_UDID" defaults write app.aidoku.Aidoku cloudflare.matrix.forceTransport -bool true
else
  xcrun simctl spawn "$DEVICE_UDID" defaults write app.aidoku.Aidoku cloudflare.matrix.forceTransport -bool false
fi
trap 'kill "$FIXTURE_PID" 2>/dev/null || true; xcrun simctl boot "$DEVICE_UDID" >/dev/null 2>&1 || true; xcrun simctl spawn "$DEVICE_UDID" defaults write app.aidoku.Aidoku cloudflare.liveIntegrationTests -bool false >/dev/null 2>&1 || true; xcrun simctl spawn "$DEVICE_UDID" defaults write app.aidoku.Aidoku cloudflare.matrix.forceTransport -bool false >/dev/null 2>&1 || true' EXIT

if [[ "${AIDOKU_SOURCE_BACKUP:-}" != "" ]]; then
  APP_DATA="$(xcrun simctl get_app_container "$DEVICE_UDID" app.aidoku.Aidoku data)"
  if [[ -f "$AIDOKU_SOURCE_BACKUP" ]]; then
    mkdir -p "$APP_DATA/Documents/Backups"
    cp "$AIDOKU_SOURCE_BACKUP" "$APP_DATA/Documents/Backups/test-sources.aib"
  else
    echo "Backup not found: $AIDOKU_SOURCE_BACKUP" >&2
    exit 1
  fi
fi

cd "$ROOT"
run_live_suite() {
  xcodebuild \
    -project Aidoku.xcodeproj \
    -scheme Aidoku \
    -destination "$CF_SIMULATOR" \
    -derivedDataPath "${CF_DERIVED_DATA_PATH:-${TMPDIR:-/tmp}/aidoku-cf-live-tests}" \
    -skipMacroValidation \
    -skipPackagePluginValidation \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    test \
    "-only-testing:AidokuTests/$1"
}

# Keep live suites separate so one source cannot clear another site's
# Cloudflare progress log while the matrix is being measured.
run_live_suite ProductionSiteMatrixTests
run_live_suite ProductionExpiryIntegrationTests
run_live_suite CloudflareIntegrationTests
run_live_suite TurnstileFixtureIntegrationTests
run_live_suite ScrapingCourseChallengeIntegrationTests
