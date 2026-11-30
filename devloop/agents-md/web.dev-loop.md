<!-- Paste into AGENTS.md of yoink-lab-web (and any future web-only Yoink repo), under the existing Yoink Labs paragraph. -->

## Dev loop

Every lane follows the same loop. Each stage is a skill in `.agents/skills/`
(`.claude/skills` points at the same folder):

`/context` → work → `/quality` → `/test` → `/ship`

- **/context** — lane primer: reads this file, the Yoink Labs skill and only
  the docs for the area the lane touches; reports what is in flight.
- **/quality** — opens the PR first, reviews correctness/security and
  maintainability, fixes every verified finding, harvests CI and review bots.
- **/test** — keeps the suite small and truthful; adds a test only for a
  critical path; checks the Sentry/PostHog rules; harvests again.
- **/ship** — polls, fixes and merges the PR into `main` automatically as soon as checks pass (no human approval step).

**"Run the dev loop"** means: invoke `/quality`, then `/test`, then `/ship`,
in order, without stopping unless there is a real blocker.

**Merging to `main` deploys.** Cloudflare Workers Builds deploys every push to
`main`; GitHub Actions only run checks. Never deploy from a lane or a laptop.
Legal pages stay drafts; no PostHog in production until the privacy page
covers it.

Utilities: `/audit` (hunt bugs in what you just did), `/finalize` (full local
CI before a push).
