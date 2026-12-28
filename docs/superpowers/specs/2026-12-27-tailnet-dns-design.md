# Ad and threat blocking over the tailnet: design

Ticket #225. Date: 2026-12-27. Status: draft, for Alex's approval.

## Intent

Alex wants the LAN's ad and threat blocking (Blocky, ticket #164, ADR 0012)
on their phone and laptop away from home, and on the household's devices
too. Those devices already run Tailscale. The tailnet's DNS (Domain Name
System) setting points them at Blocky on the nuc, so every lookup they make,
on mobile data or someone else's Wi-Fi, is filtered the same way as at home.
Their lookups go into the query log like a LAN device's (Alex agreed to
this, 2026-12-26).

## Goals

- Alex's devices (members of Alex's tailnet) and the household user's
  devices (a separate Tailscale account with the nuc shared to it) resolve
  through Blocky whenever Tailscale is on, wherever they are.
- Blocked names are blocked as on the LAN: the same lists, groups and allow
  and deny entries.
- The query log names each tailnet device, as it names LAN devices.
- An alert fires when Blocky stops answering on the tailnet path.

## Non-goals

- Friends the nuc is shared with for games (ADR 0011) and the tenant's VMs
  get no DNS service. They keep the access they have today.
- No DNS over TLS or HTTPS from the internet; nothing becomes public (ADR
  0011's "nothing is public" holds).
- No change to the nuc's own lookups. It keeps `--accept-dns=false` and its
  resolver stays the router.
- No change to the LAN's DNS (the router hands out the nuc and the NAS, as
  now).

## Anti-goals

- Lookups that bypass the blocking while Tailscale is on. That rules out a
  second, unfiltered resolver (below).
- Any tailnet address, the tailnet name, device names, or the household
  user's email in the repository, its issues or pull requests. Those stay in
  the Tailscale admin consoles and in sops.
- Opening port 53 to every peer of the nuc.

## Constraints

- Tailscale races every global nameserver. Its forwarder starts each lookup
  on all the configured resolvers at once and takes the first answer; only
  well-known public resolvers' plain-DNS copies start slightly later, and
  their DNS-over-HTTPS copies start at once (`net/dns/resolver/forwarder.go`,
  `resolversWithDelays` and the race in `forwardWithDestChan`, read on
  `main` at b3c6c81757, 2026-12-25). A second resolver is therefore not a
  fallback but a peer, and an unfiltered one answers many lookups first.
- The access policy can name one share recipient by login email ("To write
  access rules that apply to a shared machine, you can use the email
  address of the recipient", tailscale.com/kb/1084/sharing, checked
  2026-12-27), so the household user can get port 53 without
  `autogroup:shared`.
- A shared machine "will typically" keep its IPv4 address in the
  recipient's tailnet, but can get another if that address is taken there
  (same page). The household tailnet's DNS setting uses the address its own
  console shows for the nuc.
- Tailscale's docs say nothing about a recipient tailnet using a shared
  machine as its nameserver. This is the first thing checked live (Rollout,
  step 1). If it does not work, stop and come back to Alex: the fallback is
  inviting the household user into Alex's tailnet (option B, below), which
  is a new decision.
- Blocky listens on the LAN address only (`homeserver.dns.listenAddresses`).
  The nuc's tailnet address must not enter the repository, and it only
  exists once `tailscaled` is up.
- tailscaled handles some ports in its own network stack, out of nftables'
  sight (docs/runbooks/tailscale.md). Port 53 is not one of them on the nuc
  today; the VM test must show the queries reaching Blocky through the
  kernel, not some tailscaled path.
- Query-log client names come from the router's reverse lookups
  (`clientLookup.upstream = router`), which know nothing of `100.x`
  addresses.

## Approaches

### Who gets it: the household user's devices

- **A. Keep the share; set DNS in the household tailnet (chosen by Alex,
  2026-12-27).** The policy grants port 53 to their email; their own
  tailnet's DNS page names the nuc, with "Override local DNS". No change for
  them day to day, and no access beyond games plus DNS. Cost: the setting
  lives in their console, set up once with Alex.
- B. Invite them into Alex's tailnet as a member. One DNS setting covers
  everyone, but they re-log their devices, count against the plan's users,
  and need a tighter rule than other members. Not chosen; it is the
  fallback if A turns out not to work (Constraints).

### A second resolver

- **None (chosen by Alex, 2026-12-27), until the NAS runs NixOS** and can
  run a matching Blocky on the tailnet. Cost: with the nuc down, a device
  with Tailscale on resolves nothing until Tailscale is turned off. The nuc
  being down already stops games and admin access, and the alerts below
  report it.
- A public resolver: rejected, it races the nuc and lets ads through.
- The NAS's Pi-hole on the tailnet: deferred, it means installing Tailscale
  on the NAS outside NixOS.

### Getting tailnet queries to Blocky (Claude's call)

- **Redirect in nftables (proposed).** A NAT (network address translation)
  rule sends UDP and TCP port 53 arriving on `tailscale0` to Blocky's LAN
  address. The source address is kept, so Blocky sees the tailnet device.
  The rule names no tailnet address, so nothing private enters the
  repository, and it works whatever address the nuc gets. The input
  firewall admits port 53 on `tailscale0` after translation.
- Blocky listening on the tailnet address too: needs the address at run
  time, through sops or a generated file, and a restart ordering on
  tailscaled. More moving parts for the same result.
- Blocky on `0.0.0.0`: clashes with systemd-resolved's stub on
  127.0.0.53:53 and would answer on every interface.

## Design

### The nuc (repository)

1. **Redirect.** A new option, for example
   `homeserver.dns.tailnet.enable` (the builder names it), adds
   `iifname "tailscale0"` UDP and TCP port 53 DNAT to the first entry of
   `listenAddresses`, and opens port 53 on `tailscale0` in the firewall. On
   for the nuc in `hosts/nuc/default.nix`. The comment in
   `modules/dns/default.nix` that says "never on the tailnet" changes to
   say how this is limited instead (by the access policy).
2. **Client names.** Blocky's `clientLookup` names tailnet devices.
   It takes one upstream, so it points at a resolver only the nuc uses
   (proposed: Unbound on 127.0.0.1, with forward zones sending reverse
   lookups for 100.64.0.0/10 to Tailscale's own resolver,
   100.100.100.100, and the LAN's to the router). Blocky must not answer
   clients' own reverse lookups for 100.64.0.0/10 with those names, so a
   device allowed port 53 cannot walk the range and read back every peer's
   name (Claude's call, 2026-12-27): Blocky refuses or blocks them before
   they reach Unbound. Only devices that query Blocky appear in the query
   log; friends' devices cannot reach port 53, so their names never do.
   The builder checks on the live nuc that 100.100.100.100 answers PTR
   queries with `--accept-dns=false` before relying on it. If it does not,
   the fallback is a sops secret mapping names to addresses. Either way no
   name or address is in the repository.
3. **Probe and alert.** A blackbox DNS probe exercises the tailnet path
   from the nuc. Locally generated traffic does not cross `tailscale0`, so
   the builder decides how (for example the same redirect in the output
   chain, matched with `fib daddr type local` within 100.64.0.0/10, so it
   catches only the nuc's own address and never Blocky's lookups to
   100.100.100.100). The probe's target is the nuc's tailnet address,
   learned at run time (for example a unit writing a Prometheus file_sd
   file from `tailscale ip -4`, like `secondaryTargetsFile`), never written
   into the repository. Requirement: removing the redirect makes the probe
   fail, and the alert follows the existing DNS alerts' pattern
   (`DnsServerDown`, `DnsServerNotBlocking`: name, `for`, runbook link),
   with a promtool test.
4. **dns-watch.** Tailnet clients appear in the per-client threat metrics
   like LAN clients. No change expected; the builder checks the labels with
   a tailnet-shaped client in the test.

### Tests

- `tests/dns.nix` or `tests/tailscale.nix` (Headscale in place of
  Tailscale's service): a tailnet client resolves a public name and gets
  `0.0.0.0` for a listed ad domain through the nuc's tailnet address; the
  query log shows the client. Negative control: without the redirect, the
  lookup fails.
- Policy: a client limited to the game ports (like a share recipient)
  cannot reach port 53, while one granted it can. Headscale has no sharing
  (ADR 0011), so the real share is checked live.
- Flake checks and alert-rule tests as for any change.

### Outside the repository (Alex, with runbook steps)

- **Alex's access policy:** add `udp:53` and `tcp:53` to the
  `autogroup:member → tag:server` grant, and a new grant from the household
  user's email to `tag:server` for `udp:53` and `tcp:53`. A policy test
  that a game-only share recipient is denied 53, if the console's `tests`
  section can express it.
- **Alex's tailnet DNS page:** a global nameserver, the nuc's tailnet IPv4
  address, with "Override local DNS" on. No second nameserver.
- **The household tailnet's DNS page,** with them: the same, using the
  address their console shows for the nuc.
- Runbooks: `docs/runbooks/dns.md` and `docs/runbooks/tailscale.md` (the
  policy block, the DNS settings, what to do when the nuc is down: turn
  Tailscale off), and a short ADR 0012 amendment recording "no second
  resolver" and why.

## Rollout

1. Merge first (Claude's call, 2026-12-27): the redirect is inert until
   the policy grants port 53, and Claude does not change the server by
   hand. Then Alex adds port 53 to the policy and checks from one of their
   devices and one household device that the nuc's tailnet address answers.
   That settles the household-tailnet question; if the household device
   cannot use it, stop and come back to Alex (option B).
2. DNS settings in both consoles (Override local DNS, no second nameserver).
3. Acceptance, from the ticket: a household device on mobile data resolves
   through Blocky and a listed ad domain is blocked; a game-only share
   recipient cannot reach port 53 (or, with no such friend to hand, the
   policy test and the VM test stand in, said so on the ticket); the query
   log shows the device by name.

## Left to the builder

- Option names, file layout, where the NAT rule lives.
- How the probe reaches the tailnet path (requirement above).
- Whether the VM test extends `tests/dns.nix` or `tests/tailscale.nix`.
