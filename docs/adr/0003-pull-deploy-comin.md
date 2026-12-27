# ADR 0003: Pull-based deployment with comin, validated by GitHub Actions

Date: 2026-09-07. Status: accepted.

## Context
Options were: push from the workstation (`nixos-rebuild --target-host`), a self-hosted GitHub Actions runner on the server, or the server pulling from the repo. The repo is public so it can serve as portfolio evidence, which makes a self-hosted runner risky: anyone's pull request could run code on the machine.

## Decision
GitHub-hosted Actions run `nix flake check`, build the system closure and check formatting on every pull request and push. The server runs comin, which polls `main` roughly every 60 seconds and runs `nixos-rebuild switch` on new commits. A manual push target remains for emergencies. A weekly Action opens a pull request bumping `flake.lock`.

## Consequences
- Nothing on the server accepts inbound connections for deployment.
- Deploy latency is about a minute after merge.
- CI (continuous integration) cannot test hardware-specific behaviour; the VM build catches most config errors.
- `main` is protected by a ruleset requiring a pull request, added 2026-09-13
  after a defect reached `main` unreviewed. The repository was also found to be
  private on that date, contrary to this record; it was made public, which is
  what makes rulesets and unmetered Actions minutes available and lets comin
  pull without credentials.
- Broken commits on `main` are caught by CI before merge; if one slips through, the previous generation still boots.
- As built (ticket 0.4, #4, 2026-09-29): the workflow runs `just check`, which
  covers the three checks above plus `.editorconfig` conformance, and `check`
  is a required status check on `main`, so a red pull request cannot merge.
  The weekly `flake.lock` pull request is ticket 2.2 and does not exist yet.
  See `docs/runbooks/ci.md`.
- As built (ticket 2.1, #16, 2026-10-20): `modules/base/comin.nix` polls
  `main` every 60 seconds over HTTPS. comin's testing branch is turned off,
  since a push to `testing-nuc` would deploy without a pull request; the flake
  check `comin` confirms it is ignored. Commit signatures are not checked.
  GitHub makes the squash merges and signs them with its own key, so trusting
  that key proves only that a commit came through GitHub, which the ruleset
  already ensures; requiring Alex's key would mean merging locally and
  pushing to `main`, which the ruleset forbids. The risk accepted is that
  whoever controls the GitHub account, or GitHub itself, can deploy to the nuc
  as root; a check against Alex's key is what would have prevented that.
  Revisit if direct pushes to `main` stop being rare: they have happened, with
  the ruleset switched off for history rewrites, which comin refuses anyway as
  not fast-forward, but an ordinary direct push would deploy unsigned.
- Also as built: comin does not run `nixos-rebuild switch`. It runs
  `switch-to-configuration` under its own profile,
  `/nix/var/nix/profiles/system-profiles/comin`, so the `system` profile moves
  only on a manual deploy, and `nixos-rebuild --rollback` does not undo a comin
  deploy. See `docs/runbooks/rollback.md`.
- As built (ticket 2.4, #19, 2026-10-22): comin skips a revert of its latest
  deployment. A revert rebuilds the out path from before that deployment, and
  comin's "already deployed" check compares a new build with that previous
  deployment rather than the current one (#123, comin 0.14.0 and upstream
  `main`). So the pull model's rollback, a revert on `main`, needs comin
  restarted when it undoes the latest deploy; the runbook says so. Still the
  right tool: the drill also showed comin leaving a generation picked from the
  boot menu alone, and a failed deploy alerting within a minute (#20, through
  comin's `postDeploymentCommand`).
- As built (ticket 2.2, #17, 2026-10-20):
  `.github/workflows/update-flake-lock.yml` opens the weekly pull request,
  written in this repo rather than taken from Determinate Systems'
  `update-flake-lock` action. That action runs a compiled bundle and five more
  third-party actions in the job holding the token that opens pull requests, and
  since the ruleset needs no approval, that token can also merge a green one,
  which comin then deploys as root. Here the job that runs Nix and fetches the
  new inputs has a read-only token, and the job with the write token runs no
  third-party code and refuses a lock that changes anything but each input's
  commit and hash, or whose new commits do not descend from the old ones on the
  input's branch. nixpkgs moves weekly; the other inputs monthly, to what their
  branch held at least seven days earlier by GitHub's push log. Nothing merges
  by itself: auto-merge stays off until a month of these pull requests has been
  seen, and is not planned for inputs other than nixpkgs. Pull requests opened
  by the workflow do not start CI until someone closes and reopens them; a
  machine account (#61) would change that. See `docs/runbooks/updates.md`.
- Amended 2026-12-26 (#224), Alex's decision: **the weekly update merges itself
  when it moves nixpkgs alone**, on the branch it already followed, once
  `check` is green; comin then deploys it. "Not planned for inputs other than
  nixpkgs" stands: any other input moving leaves the pull request for review.
  Why: the pull requests never started CI, sat for weeks (#212, #223), and the
  nuc reached the last days of 26.05's support before the 26.11 upgrade began
  (#221). nixpkgs' channel only advances once Hydra has built and tested it, and
  `check` confirms the commit is on that branch. The pull request is now opened
  with a GitHub App's token, not `GITHUB_TOKEN`, so CI starts by itself; the
  job holding it still runs no third-party code, only GitHub's own token,
  checkout and artifact actions. An alert 60 days before the release's end of
  life starts each release upgrade in time. Accepted risk: a nixpkgs commit that
  passes Hydra and CI but breaks something here deploys unreviewed; the
  previous generation still boots, and a failed deploy posts to Discord. See
  `docs/runbooks/updates.md`.
