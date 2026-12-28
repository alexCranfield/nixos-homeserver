# Tailnet DNS blocking Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Devices allowed port 53 by the tailnet's access policy resolve
through the nuc's Blocky over Tailscale, named in the query log, with a
probe and alert on that path (#225).

**Architecture:** An nftables NAT (network address translation) table
redirects port 53 arriving on `tailscale0` (and, for the probe, locally
generated traffic to the nuc's own tailnet address) to Blocky's LAN address,
so no tailnet address enters the repository. Blocky names clients through
Unbound, which forwards tailnet reverse zones to Tailscale's resolver and the
LAN's to the router; Blocky refuses clients' own tailnet reverse lookups. A
unit writes the nuc's tailnet address to a Prometheus `file_sd` file, so the
existing DNS probes and alerts cover the tailnet path under
`server="nuc-tailnet"`.

**Tech Stack:** NixOS 26.11, nftables, Blocky 0.38, Unbound, Tailscale and
Headscale (VM tests), Prometheus blackbox exporter, promtool.

**Spec:** `docs/superpowers/specs/2026-12-27-tailnet-dns-design.md`

## Global Constraints

- No tailnet address other than `100.64.0.0/10` and `100.100.100.100`, no
  tailnet name, no device name and no household email in any committed file,
  issue or pull request. `REPO=. bash /home/alex/projects/20260907_server/private-scan.sh origin/main` prints `private scan clean` before every push.
- The household user is "the household user" in every document.
- Acronyms expanded on first use in each document (CLAUDE.md).
- No second resolver anywhere (ADR 0012 amendment, Task 4).
- The nuc's own resolver stays the router; `--accept-dns=false` stays.
- Claude never deploys, restarts units on the nuc or edits the Tailscale
  policy; Alex does. Read-only SSH checks are fine.
- Local VM tests don't run under TCG for multi-VM tests; build them locally
  (`nix build .#checks.x86_64-linux.<name> --dry-run` or eval) and run them
  in CI.
- Every test gets a negative control: break the code, watch it fail, record
  it in the ledger.

## Review Focus

1. Blocky's own reverse lookups to 100.100.100.100 must never be caught by
   the output-chain redirect (a loop): Task 1's rule matches
   `fib daddr type local` only; Task 2's test fails if client naming breaks.
2. A device allowed port 53 asking for the reverse name of another tailnet
   address gets no name (Task 2 test).
3. LAN behaviour unchanged: LAN reverse lookups, LAN client names in the
   query log, and every existing `tests/dns.py` subtest still pass (Tasks 2
   and 3 run the `dns` check).
4. Tailscale not yet up at boot: the targets unit retries and the file
   appears later; Blocky is unaffected (Task 3 test restarts tailscaled).
5. A share recipient limited to game ports cannot reach port 53 (Task 1
   policy subtest).

---

### Task 1: Redirect tailnet DNS to Blocky

**Files:**
- Create: `modules/dns/tailnet.nix` (imported from `modules/dns/default.nix`)
- Modify: `modules/dns/default.nix` (import; rewrite the "Port 53 on the LAN
  port only, never on the tailnet" comment), `hosts/nuc/default.nix`
  (`homeserver.dns.tailnet.enable = true;`)
- Test: `tests/tailscale.nix`, `tests/tailscale.py`

**Interfaces:**
- Produces: option `homeserver.dns.tailnet.enable` (bool, default false);
  nftables table `ip tailnet-dns` with chains `prerouting` (type nat, hook
  prerouting, priority dstnat) and `output` (type nat, hook output,
  priority -100); firewall port 53 UDP and TCP on `tailscale0`.

- [ ] **Step 1: Write the failing subtests** in `tests/tailscale.py`:
  `"DNS over the tailnet reaches Blocky"`: with a Headscale policy granting
  the client `udp:53` and `tcp:53` on the nuc, `dig +time=3 @<nuc tailnet
  ip> tailnet-check.home.arpa` from `client` returns the record the test
  declares in `tests/tailscale.nix`
  (`homeserver.dns.records."tailnet-check.home.arpa" = [ "192.0.2.53" ];`),
  over UDP and with `+tcp`; `ad.test` (added via `homeserver.dns.deny`)
  returns `0.0.0.0`. `"a game-only policy closes port 53"`: with the policy
  granting only `tcp:25565`, the same lookup times out (assert dig's exit
  status 9 and "timed out" in its output).
- [ ] **Step 2: Build and run the check in CI or locally where it can run;
  expected: the first subtest fails** (timeout: nothing redirects port 53).
- [ ] **Step 3: Implement `modules/dns/tailnet.nix`.** Prerouting:
  `iifname "tailscale0" fib daddr type local` + `udp dport 53` and
  `tcp dport 53` → `dnat ip to <head listenAddresses>`. Output:
  `ip daddr 100.64.0.0/10 fib daddr type local` + the same ports → the same
  DNAT. Assertion: enabling it with `listenAddresses == [ ]` fails
  evaluation with a clear message. Open 53 on `tailscale0`.
- [ ] **Step 4: Run; both subtests pass.** Negative control: build with
  `tailnet.enable = false` in the test, watch the first subtest fail; ledger
  it.
- [ ] **Step 5: Commit** `Redirect tailnet DNS to Blocky (#225)`.

### Task 2: Name tailnet clients without leaking names

**Files:**
- Modify: `modules/dns/unbound.nix`, `modules/dns/default.nix`
  (`clientLookup.upstream`), `modules/dns/tailnet.nix` (the refusal)
- Test: `tests/tailscale.py`, `tests/dns.py` (unchanged subtests must pass)

**Interfaces:**
- Consumes: Task 1's option.
- Produces: Unbound forward zones `64.100.in-addr.arpa` …
  `127.100.in-addr.arpa` → `100.100.100.100` (only when
  `tailnet.enable`) and `1.168.192.in-addr.arpa` → the router (always), each
  with `local-zone: "<zone>." nodefault` and `domain-insecure`; Blocky
  `clientLookup.upstream = "127.0.0.1:<unboundPort>"`.

- [ ] **Step 1: Write the failing subtests** in `tests/tailscale.py`:
  `"the query log names tailnet clients"`: after the client's lookup, the
  query log's latest row for `tailnet-check.home.arpa` has `client_name`
  equal to the client's MagicDNS name (headscale's `client.tailnet`, as the
  name Blocky stores; check the exact form once and pin it). `"clients
  cannot read tailnet names"`: `dig +short -x <nuc tailnet ip> @<nuc tailnet
  ip>` from `client` prints no name. `"dns-watch labels tailnet
  clients"`: after the client looks up `threat.test` (on a `threats` test
  list), `homeserver_dns_threat_blocks` has `client` equal to the same name
  (spec, item 4).
- [ ] **Step 2: Run; the naming subtest fails** (router knows no 100.x
  names).
- [ ] **Step 3: Implement.** Unbound zones as in Interfaces. Blocky refuses
  clients' PTR lookups under the 64 tailnet reverse zones before they reach
  Unbound; prefer `customDNS` or a conditional mapping over a denylist group,
  so the refusals do not count as ad blocks in metrics, and record the
  choice in a comment.
- [ ] **Step 4: Run `tailscale` and `dns` checks; all pass.** Negative
  controls: drop the refusal and watch "clients cannot read tailnet names"
  fail; point `clientLookup` back at the router and watch naming fail.
- [ ] **Step 5: Commit** `Name tailnet DNS clients from Tailscale (#225)`.

### Task 3: Probe and alert on the tailnet path

**Files:**
- Modify: `modules/dns/tailnet.nix` (targets unit),
  `modules/observability/probes.nix` (`dnsTargets` gains the file),
  `modules/observability/rules.nix` (new alert, timing default)
- Test: `tests/tailscale.py`, `tests/alert-rules/dns.yml`

**Interfaces:**
- Consumes: Task 1's output-chain rule.
- Produces: unit `dns-tailnet-targets.service` plus a timer every 5
  minutes, writing `/run/dns-tailnet/targets.json` atomically, mode 0644,
  content `[{"targets":["<tailscale ip -4>"],"labels":{"server":"nuc-tailnet"}}]`,
  and `[]` while Tailscale has no address; `dns_resolve` and `dns_blocked`
  read it with `file_sd_configs` when `homeserver.dns.tailnet.enable`; alert
  `DnsTailnetProbeMissing`, expr
  `absent(probe_success{job="dns_resolve",server="nuc-tailnet"})`, `for`
  `15m` (same reason as `DnsNasProbeMissing`).

- [ ] **Step 1: Write the failing tests.** promtool, in
  `tests/alert-rules/dns.yml`: `DnsTailnetProbeMissing` fires after 15m
  with no series and not at 14m; `DnsServerDown` fires for
  `server="nuc-tailnet"` with `probe_success == 0`. VM, in
  `tests/tailscale.py`: `"the tailnet path is probed"` waits for
  `probe_success{job="dns_blocked",server="nuc-tailnet"} == 1`, then deletes
  the output chain (`nft delete chain ip tailnet-dns output`) and waits for
  `probe_success{job="dns_resolve",server="nuc-tailnet"} == 0`.
- [ ] **Step 2: Run; both fail** (no rule, no target).
- [ ] **Step 3: Implement** the unit, timer, probe wiring and alert.
- [ ] **Step 4: Run `alert-rules`, `tailscale`, `dns`; all pass.** Negative
  control: the chain deletion above is the VM one; for promtool, change the
  label in the expr and watch the test fail.
- [ ] **Step 5: Commit** `Probe Blocky over the tailnet (#225)`.

### Task 4: Docs and decision record

**Files:**
- Modify: `docs/runbooks/dns.md`, `docs/runbooks/tailscale.md` (policy
  block: `udp:53`, `tcp:53` added to the member grant, and a grant from
  `"<household user's email>"` to `tag:server` for them; the `tests` entry
  denying 53 to a game-only share if the console accepts it; the DNS page
  settings for both tailnets; what to do when the nuc is down),
  `docs/runbooks/observability.md` (alert row),
  `docs/adr/0012-lan-dns-blocky-unbound.md` (dated amendment: tailnet
  clients, no second resolver and why, with the forwarder citation from the
  spec), `README.md` only if it lists `modules/dns` files.

- [ ] **Step 1:** Write the changes; private scan clean.
- [ ] **Step 2:** `nix flake check --no-build` passes (doc-only checks).
- [ ] **Step 3: Commit** `Document tailnet DNS (#225)`.

### Task 5: Pull request, merge, live checks (Alex in the loop)

- [ ] Push, open the PR with the ticket's acceptance criteria as a
  checklist, CI green, final whole-branch review, Alex approves, merge.
- [ ] After comin deploys (read-only checks): `nft list table ip
  tailnet-dns` present; the probe reports `server="nuc-tailnet"` = 1;
  `DnsTailnetProbeMissing` inactive.
- [ ] Alex edits the policy and both tailnets' DNS pages (runbook). Then:
  a household device on mobile data resolves through Blocky and a listed ad
  domain is blocked; the query log names it; port 53 is closed to a
  game-only share (or the policy test stands in, said so). If the household
  tailnet cannot use the shared nuc, stop and bring option B to Alex.
- [ ] Close #225 with the verification comment.
