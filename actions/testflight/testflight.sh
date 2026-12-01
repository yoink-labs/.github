#!/usr/bin/env bash
# Yoink Labs TestFlight pipeline. Runs on the Mac Studio self-hosted runner.
# Zero per-repo config: project, scheme, bundle id, team, version and the
# App Store Connect app are all detected. Never prints key material and never
# submits for App Store (production) review.
set -euo pipefail
export LANG=en_US.UTF-8
export LC_ALL=en_US.UTF-8

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf '::warning::%s\n' "$*"; }
die()  { printf '::error::%s\n' "$*"; exit 1; }

HERE="${YOINK_ACTION_DIR:?}"
ASC="/usr/bin/ruby $HERE/asc.rb"

# ---- 0. Runner-local config (lives only on the Mac Studio, never in git) ----
CONF="${YOINK_CI_CONF:-$HOME/.yoink-ci/asc.env}"
[[ -r "$CONF" ]] || die "Missing $CONF on the runner. See yoink-labs/.github README (one-time setup)."
# shellcheck disable=SC1090
source "$CONF"
: "${ASC_KEY_ID:?ASC_KEY_ID not set in $CONF}"
: "${ASC_ISSUER_ID:?ASC_ISSUER_ID not set in $CONF}"
ASC_KEY_PATH="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8}"
[[ -r "$ASC_KEY_PATH" ]] || die "API key file not found at the configured path (checked existence only)."
export ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_PATH
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

# ---- 1. Should this push build at all? ----
MSG="$(git log -1 --pretty=%B)"
if grep -qiE '\[(skip testflight|skip tf|skip ci)\]' <<<"$MSG"; then
  log "Commit asks to skip TestFlight. Done."; exit 0
fi
if [[ -f project.yml ]]; then
  log "XcodeGen project found; generating .xcodeproj"
  command -v xcodegen >/dev/null || die "xcodegen not installed on the runner (brew install xcodegen)"
  xcodegen generate --quiet
fi
WS="$(find . -maxdepth 2 -name '*.xcworkspace' -not -path '*/.*' -not -path '*.xcodeproj/*' | head -1)"
PROJ="$(find . -maxdepth 2 -name '*.xcodeproj' -not -path '*/.*' | head -1)"
if [[ -n "$WS" ]]; then CONTAINER=(-workspace "$WS"); elif [[ -n "$PROJ" ]]; then CONTAINER=(-project "$PROJ"); else
  log "No Xcode project in this repo yet. Nothing to build."; exit 0
fi
xcodebuild -version | head -1

# ---- 2. Detect scheme, bundle id, team, marketing version ----
SCHEME="${YOINK_SCHEME:-}"
if [[ -z "$SCHEME" ]]; then
  LIST="$(xcodebuild "${CONTAINER[@]}" -list -json 2>/dev/null)"
  NAME="$(basename "${PROJ:-$WS}" | sed -E 's/\.(xcodeproj|xcworkspace)$//')"
  SCHEME="$(jq -r --arg n "$NAME" '(.project // .workspace) as $p | ($p.schemes // []) as $s
            | if ($s | index($n)) then $n else ($s[0] // "") end' <<<"$LIST")"
fi
[[ -n "$SCHEME" ]] || die "Could not detect a scheme; pass 'scheme' in the caller workflow."

SETTINGS="$(xcodebuild "${CONTAINER[@]}" -scheme "$SCHEME" -configuration Release \
  -sdk iphoneos -showBuildSettings -json 2>/dev/null)"
APPSET="$(jq -c '[.[] | select(.buildSettings.WRAPPER_EXTENSION == "app")][0].buildSettings' <<<"$SETTINGS")"
[[ "$APPSET" != "null" ]] || die "Scheme $SCHEME has no iOS app target."
BUNDLE_ID="$(jq -r '.PRODUCT_BUNDLE_IDENTIFIER' <<<"$APPSET")"
TEAM_ID="$(jq -r '.DEVELOPMENT_TEAM // empty' <<<"$APPSET")"; TEAM_ID="${TEAM_ID:-${YOINK_TEAM_ID:-64PUT29XZ8}}"
MARKETING="$(jq -r '.MARKETING_VERSION // empty' <<<"$APPSET")"
COMMITTED_BUILD="$(jq -r '.CURRENT_PROJECT_VERSION // "0"' <<<"$APPSET" | sed -E 's/[^0-9].*$//')"
[[ -n "$MARKETING" ]] || die "MARKETING_VERSION is empty for $SCHEME."
echo "scheme=$SCHEME bundle=$BUNDLE_ID team=$TEAM_ID version=$MARKETING committedBuild=${COMMITTED_BUILD:-0}"

# ---- 3. Find the App Store Connect app (by bundle id) ----
APP_ID="$($ASC app-id "$BUNDLE_ID")" || die "No App Store Connect app for $BUNDLE_ID that this API key can see. Create the app record in App Store Connect (one time), or check the key's team."
echo "appStoreConnectApp=$APP_ID"

# ---- 4. Next build number: always above everything already uploaded ----
LATEST="$($ASC max-build "$APP_ID")"
FLOOR="${YOINK_BUILD_FLOOR:-0}"
BUILD=$(( $( printf '%s\n' "$LATEST" "${COMMITTED_BUILD:-0}" "$FLOOR" | sort -n | tail -1 ) + 1 ))
echo "latestUploaded=$LATEST -> building $MARKETING ($BUILD)"
echo "### TestFlight: $MARKETING ($BUILD)" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

# ---- 5. Archive (automatic signing with the API key; build number stamped, not committed) ----
WORK="${RUNNER_TEMP:-/tmp}/yoink-tf-$$"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT
AUTH=(-allowProvisioningUpdates -authenticationKeyPath "$ASC_KEY_PATH"
      -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")

# Optional Sentry DSN from a runner-local file, never from GitHub secrets and
# never printed (including under `set -x` or Actions debug). Missing file is a
# no-op so apps without a DSN (or without Sentry wired yet) keep building.
# Path: ~/.yoink-ci/sentry/<bundle-id>.dsn (override with YOINK_SENTRY_DSN_FILE).
_yoink_sentry_archive() {
  # $@ is extra xcodebuild build settings (e.g. SENTRY_DSN=...). Caller must
  # have already disabled xtrace if a secret is on the argument list.
  xcodebuild archive "${CONTAINER[@]}" -scheme "$SCHEME" -configuration Release \
    -sdk iphoneos -destination 'generic/platform=iOS' \
    -archivePath "$WORK/App.xcarchive" -derivedDataPath "$WORK/dd" "${AUTH[@]}" \
    DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Automatic CURRENT_PROJECT_VERSION="$BUILD" \
    "$@" \
    -quiet
}

log "Archiving"
_SENTRY_FILE="${YOINK_SENTRY_DSN_FILE:-$HOME/.yoink-ci/sentry/${BUNDLE_ID}.dsn}"
_XTRACE_ON=0
case "$-" in *x*) _XTRACE_ON=1; set +x ;; esac
_SENTRY_DSN=""
if [[ -r "$_SENTRY_FILE" ]]; then
  _SENTRY_DSN="$(tr -d '[:space:]' < "$_SENTRY_FILE" || true)"
fi
if [[ "$_SENTRY_DSN" == https://* ]]; then
  _yoink_sentry_archive "SENTRY_DSN=${_SENTRY_DSN}"
  unset _SENTRY_DSN _SENTRY_FILE
  [[ "$_XTRACE_ON" == 1 ]] && set -x
  log "Archive includes SENTRY_DSN from the runner-local file"
else
  unset _SENTRY_DSN _SENTRY_FILE
  [[ "$_XTRACE_ON" == 1 ]] && set -x
  log "No runner-local SENTRY_DSN for this bundle id; archive uses the committed setting (empty = SDK off)"
  _yoink_sentry_archive
fi
unset _XTRACE_ON

PLIST="$(find "$WORK/App.xcarchive/Products/Applications" -maxdepth 2 -name Info.plist | head -1)"
GOT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
GOT_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
[[ "$GOT_BUILD" == "$BUILD" ]] || die "Archive has CFBundleVersion $GOT_BUILD, expected $BUILD. Info.plist must use \$(CURRENT_PROJECT_VERSION)."
[[ "$GOT_VER" == "$MARKETING" ]] || die "Archive version $GOT_VER != MARKETING_VERSION $MARKETING."

# ---- 6. Export + upload ----
cat > "$WORK/ExportOptions.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
  <key>testFlightInternalTestingOnly</key><false/>
</dict></plist>
PL
log "Exporting and uploading to App Store Connect"
xcodebuild -exportArchive -archivePath "$WORK/App.xcarchive" -exportPath "$WORK/export" \
  -exportOptionsPlist "$WORK/ExportOptions.plist" "${AUTH[@]}"

# ---- 7. Wait for Apple to finish processing ----
log "Waiting for processing (usually 5-20 min)"
BUILD_ID="$($ASC wait-build "$APP_ID" "$MARKETING" "$BUILD" "${YOINK_PROCESSING_TIMEOUT_MIN:-60}")"
echo "buildId=$BUILD_ID"

# ---- 8. Hand it to testers ----
NOTES="$WORK/notes.txt"
{ echo "Build $MARKETING ($BUILD) from ${GITHUB_SHA:0:7}"; echo; git log -1 --pretty=%B | head -c 3500; } > "$NOTES"
# Only create the external group when this run will actually use it.
# Passing an empty name makes asc.rb ensure-groups skip it.
ENSURE_EXTERNAL=""
SUBMIT_EXTERNAL=0
if [[ "${YOINK_EXTERNAL:-false}" == "true" ]]; then
  ENSURE_EXTERNAL="$YOINK_EXTERNAL_GROUP"
  SUBMIT_EXTERNAL=1
fi
$ASC ensure-groups "$APP_ID" "$YOINK_INTERNAL_GROUP" "$ENSURE_EXTERNAL"
# distribute: internal always; external + TestFlight (beta) review when enabled.
# Exit 10 = uploaded and internal OK, but the external step needs a human (warning, not failure).
set +e
$ASC distribute "$APP_ID" "$BUILD_ID" "$YOINK_INTERNAL_GROUP" "$YOINK_EXTERNAL_GROUP" "$NOTES" "$SUBMIT_EXTERNAL"
RC=$?
set -e
case $RC in
  0)  echo "- Internal: $YOINK_INTERNAL_GROUP" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
      if [[ $SUBMIT_EXTERNAL == 1 ]]; then echo "- External: $YOINK_EXTERNAL_GROUP (TestFlight beta review submitted)" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; fi ;;
  10) warn "Build $BUILD is on TestFlight for internal testers, but the external step did not complete (see log above)." ;;
  *)  die "Distribution failed (exit $RC)." ;;
esac
log "Done: $MARKETING ($BUILD)"
