# Self-merging nixpkgs updates and an end-of-life alert (#224) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The weekly `flake.lock` pull request runs CI by itself, merges itself when it only moves nixpkgs within its release and CI is green, and an alert fires 60 days before the pinned NixOS release reaches end of life.

**Why:** a pull request opened with the workflow's `GITHUB_TOKEN` starts no other workflow, so CI never ran on #212 (five weeks) or #223 until closed and reopened by hand, and the 26.11 upgrade (#221) started days before 26.05's end of life. Alex decided on 2026-12-26 that a green nixpkgs-only update may merge without his review.

**Architecture:** the `pr` job of `.github/workflows/update-flake-lock.yml` swaps `GITHUB_TOKEN` for a one-hour token from a GitHub App installed on this repository only, minted by GitHub's own `actions/create-github-app-token`. Pushes and pull requests made with it start CI. `scripts/flake_update.py check`, which already runs in that job with no third-party code, also decides whether the update is nixpkgs-only; if so the job turns on GitHub's auto-merge (squash), which merges once the required `check` is green, and otherwise turns it off. The end-of-life date is computed in Nix from `lib.trivial.release` and exported to Prometheus as a textfile metric; a new rule fires 60 days ahead.

**Spec:** issue #224 and Alex's decisions of 2026-12-26 (project memory).

## What Alex does (Claude can't)

1. **Create a GitHub App** (Settings → Developer settings → GitHub Apps → New): name e.g. `nixos-homeserver-updates`; no homepage needed; **Webhook off**; repository permissions **Contents: Read and write**, **Pull requests: Read and write** (Metadata read is automatic), nothing else; "Only on this account". Generate a private key (a `.pem` download).
2. **Install it on `nixos-homeserver` only** ("Only select repositories").
3. **Add to the repository** (Settings → Secrets and variables → Actions): variable `UPDATE_APP_CLIENT_ID` (the App's **Client ID**, on its settings page; `create-github-app-token` deprecated the App ID), secret `UPDATE_APP_PRIVATE_KEY` (the whole `.pem`). Then delete the downloaded `.pem`, or keep it in the password manager. It is never pasted into chat.
4. **Turn on "Allow auto-merge"** (Settings → General → Pull requests).
5. **Review and merge this plan's pull request** (it changes the merge rules themselves, so it does not merge itself).

## Global Constraints

- The job holding the App token runs no third-party code: GitHub's `actions/checkout`, `actions/download-artifact`, `actions/create-github-app-token` (all pinned by commit SHA), git, `gh`, and this repo's `flake_update.py` on the runner's Python. Nix and the new inputs stay in the read-only `update` job, as now.
- Auto-merge only when **every** moved lock node is `nixpkgs`, on the same `original.ref`, and `check` found no problem. Any other input moving, the monthly run included, leaves the pull request for Alex.
- `main`'s ruleset is unchanged: required `check`, strict (up to date), no force pushes. The App is not a bypass actor.
- No private names in any file, commit, pull request or issue. Commits: imperative subject under 72 characters, no attribution trailers.

## Review Focus

1. **The auto-merge decision** must be false for any lock where a node other than nixpkgs moved, including an input of an input; pinned by unit tests (Task 1).
2. **A week that turns from nixpkgs-only to mixed** (the carried pull request gains other inputs) must turn auto-merge off; pinned by the workflow step always setting it one way or the other (Task 2).
3. **Token scope:** the App token exists only in the `pr` job, only after the `update` job's artifact is checked.
4. **End-of-life dates:** `YY.05` ends `20YY-12-31`, `YY.11` ends `20(YY+1)-06-30`; pinned by an evaluation check (Task 3).
5. **The alert** fires inside 60 days and not outside; pinned by a promtool unit test (Task 3).

---

### Task 1: The nixpkgs-only decision in `flake_update.py`

**Files:** `scripts/flake_update.py`, new `tests/flake-update.py` (unittest, run as a flake check `flake-update` on the build's Python), `.github/ci-shards.json`.

- [ ] RED: tests for `nixpkgs_only(old, new) -> bool`: true when only `nixpkgs` moved; false when `home-manager` moved too; false when an input of an input (e.g. `flake-compat`) moved; false when nothing moved; false when `nixpkgs`'s `original.ref` differs. Run; expect failure (no such function).
- [ ] GREEN: implement it, and `check --auto-merge <file>` writing `true` or `false`. The pull request body says which, and why.
- [ ] Commit: `Decide in flake_update.py whether an update is nixpkgs-only`.

### Task 2: The App token and auto-merge in the workflow

**Files:** `.github/workflows/update-flake-lock.yml`.

- [ ] `pr` job: a first step `actions/create-github-app-token` (pinned SHA) with `client-id: ${{ vars.UPDATE_APP_CLIENT_ID }}`, `private-key: ${{ secrets.UPDATE_APP_PRIVATE_KEY }}`, scoped to this repository; checkout and `gh` use its token; commits authored as the App's bot user.
- [ ] After opening or updating the pull request: `gh pr merge --auto --squash "$pr"` when `auto-merge` is `true`, else `gh pr merge --disable-auto "$pr" || true`.
- [ ] If the App variables are missing, fail the job with a clear message rather than falling back to `GITHUB_TOKEN` (which would silently bring back the no-CI pull requests).
- [ ] The body no longer tells Alex to close and reopen.
- [ ] Commit: `Open the weekly update with an App token and auto-merge nixpkgs-only`.

### Task 3: End-of-life alert

**Files:** `modules/observability/` (rules and a textfile metric), `tests/alert-rules.nix`, `flake.nix` (an evaluation check).

- [ ] RED: an evaluation check that the end-of-life function gives `2026-12-31` for `26.05` and `2027-06-30` for `26.11`; a promtool test that `NixosReleaseEndOfLife` fires at 59 days and not at 61.
- [ ] GREEN: the function, the metric `homeserver_nixos_release_eol_timestamp_seconds{release}` written at boot, and the rule (warning, `for: 1h`, threshold in `defaults` like the others).
- [ ] Commit: `Alert 60 days before the NixOS release reaches end of life`.

### Task 4: The records

**Files:** `docs/adr/0003-pull-deploy-comin.md` (dated amendment: nixpkgs-only updates merge themselves; why; what still needs review), `CLAUDE.md` ("How changes reach main": the one exception), `docs/runbooks/updates.md` (the App, its secrets, rotating its key, what auto-merges, how to stop it: turn off the repository's auto-merge setting).

- [ ] Commit: `Record self-merging nixpkgs updates in ADR 0003 and the runbook`.

### Task 5: Verify after merge (with Alex)

- [ ] Run the workflow by hand from `main` (`workflow_dispatch`): the pull request is opened by the App, CI starts by itself, and if it is nixpkgs-only it merges when green, then comin deploys.
- [ ] Negative control: a run with `others: true` in a week where another input moved stays open with auto-merge off.
- [ ] The end-of-life metric on the nuc reads 2027-06-30 for 26.11, and no alert fires.
