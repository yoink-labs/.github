#!/usr/bin/env bash
# One-time: register the Mac Studio as an ORG-level GitHub Actions runner for
# yoink-labs (label yoink-ios) and run it as a background service.
# Needs: gh logged in as an org owner with the admin:org scope.
# Separate from the existing arul28/Versic and arul28/crumb runners; does not touch them.
set -euo pipefail
ORG=yoink-labs
DIR="$HOME/actions-runner-yoink"
WORK=/Volumes/Dev/actions-runner-work/yoink
NAME=mac-studio-yoink

gh auth status 2>&1 | grep -q "admin:org" || {
  echo "gh token lacks admin:org. Run: gh auth refresh -h github.com -s admin:org  (browser + passkey)"; exit 1; }

mkdir -p "$DIR" "$WORK" && cd "$DIR"
if [[ ! -x ./config.sh ]]; then
  VER="$(gh api repos/actions/runner/releases/latest --jq .tag_name | sed 's/^v//')"
  curl -fsSL -o runner.tgz "https://github.com/actions/runner/releases/download/v${VER}/actions-runner-osx-arm64-${VER}.tar.gz"
  tar xzf runner.tgz && rm runner.tgz
fi
# Short-lived registration token, piped straight in (never echoed).
./config.sh --unattended --replace --url "https://github.com/$ORG" \
  --token "$(gh api -X POST "orgs/$ORG/actions/runners/registration-token" --jq .token)" \
  --name "$NAME" --labels yoink-ios --work "$WORK"
./svc.sh install
# The stock plist sets SessionCreate=true, which starts the runner in a fresh
# security session where the login keychain is locked; codesign then fails with
# errSecInternalComponent. Run it in arul's normal login session instead.
plutil -replace SessionCreate -bool false "$HOME/Library/LaunchAgents/actions.runner.$ORG.$NAME.plist"
./svc.sh start
mkdir -p "$HOME/.yoink-ci" && chmod 700 "$HOME/.yoink-ci"
echo "Runner installed. Next: create ~/.yoink-ci/asc.env from asc.env.example (chmod 600)."
