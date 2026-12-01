#!/usr/bin/env bash
# Create a new Yoink Labs iOS app repo with TestFlight already wired.
#   scripts/new-yoink-app.sh Grain dev.yoinklabs.grain
# Steps: repo from template -> rename placeholders -> push -> register bundle id
# -> register the ADE/DAEX project -> fill Beta App Review info if the app exists.
# Run on the Mac Studio (needs gh, xcodegen, ~/.yoink-ci/asc.env).
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
ASC="/usr/bin/ruby $HERE/actions/testflight/asc.rb"
load_asc() { # shellcheck disable=SC1090
  source "$HOME/.yoink-ci/asc.env"; export ASC_KEY_ID ASC_ISSUER_ID
  export ASC_KEY_PATH="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8}"; }
review_info() { # $1 bundle, $2 name
  local id; id="$($ASC app-id "$1")" || return 1
  $ASC review-info "$id" "$YOINK_REVIEW_EMAIL" "$YOINK_REVIEW_FIRST" "$YOINK_REVIEW_LAST" \
    "$YOINK_REVIEW_PHONE" "$YOINK_FEEDBACK_EMAIL" "$2 beta from Yoink Labs."; }
if [[ "${1:-}" == "--review-info-only" ]]; then
  load_asc; review_info "${2:?bundle id}" "${3:?app name}" && echo "Beta review info set."; exit; fi
NAME="${1:?usage: new-yoink-app.sh AppName [bundle.id]}"
SLUG="$(tr '[:upper:]' '[:lower:]' <<<"$NAME" | tr -cd 'a-z0-9-')"
BUNDLE="${2:-com.yoinklabs.$SLUG}"
ORG=yoink-labs
DEST="/Volumes/Dev/Projects/yoink-labs/$SLUG"

[[ -e "$DEST" ]] && { echo "$DEST already exists"; exit 1; }
gh repo create "$ORG/$SLUG" --private --template "$ORG/ios-app-template" --clone=false
sleep 5
gh repo clone "$ORG/$SLUG" "$DEST"
cd "$DEST"
grep -rl '__APP_NAME__\|__BUNDLE_ID__' . --exclude-dir=.git | while read -r f; do
  sed -i '' -e "s/__APP_NAME__/$NAME/g" -e "s/__BUNDLE_ID__/$BUNDLE/g" "$f"; done
[[ -d App ]] && git mv App "$NAME"
sed -i "" -e "s/sources: \[App\]/sources: [$NAME]/" project.yml
git add -A && git commit -q -m "Set up $NAME from ios-app-template [skip testflight]" && git push -q
gh api -X PUT "orgs/$ORG/teams/developers/repos/$ORG/$SLUG" -f permission=push >/dev/null || true

load_asc
$ASC register-bundle "$BUNDLE" "$NAME"
command -v daex >/dev/null && daex init "$DEST" >/dev/null || true

if review_info "$BUNDLE" "$NAME"; then
  echo "Done. Push to main to get the first TestFlight build."
else
  cat <<MSG
Repo ready at $DEST. ONE manual step left (Apple has no API for it):
  App Store Connect -> Apps -> + -> New App -> iOS, name "$NAME", bundle id $BUNDLE, SKU $SLUG.
Then run:  $0 --review-info-only $BUNDLE "$NAME"
(Tester groups are created automatically on the first build. Public Beta /
external TestFlight is off unless arul asks; that also needs the Beta App
Review contact info, which that command fills.)
MSG
fi
