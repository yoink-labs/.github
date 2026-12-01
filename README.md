# yoink-labs/.github

Shared CI for Yoink Labs. iOS repos call `.github/workflows/ios-testflight.yml`
from `.github/workflows/testflight.yml` (copy: `caller/testflight.yml`):
push to `main` → archive on the Mac Studio runner → next build number → TestFlight
→ "Yoink Internal" only. Public Beta / TestFlight beta review only when arul asks.
Never App Store (production) review.

- Runner config lives only on the Mac Studio: `~/.yoink-ci/asc.env` + the `.p8` in
  `~/.appstoreconnect/private_keys/`. No GitHub secrets.
- `skills/yoink-labs/SKILL.md` is the canonical shared skill; `scripts/retrofit.sh` syncs it.
- New app: `scripts/new-yoink-app.sh <Name> [bundle.id]`.
