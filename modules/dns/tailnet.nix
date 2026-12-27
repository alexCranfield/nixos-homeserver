# Blocky over the tailnet, ticket #225
# (docs/superpowers/specs/2026-12-27-tailnet-dns-design.md).
#
# Devices on the tailnet use the nuc as their DNS (Domain Name System) server:
# Alex's tailnet, and the household user's, name the nuc's tailnet address in
# their DNS settings (docs/runbooks/tailscale.md). Blocky listens on the LAN
# (local area network) address only, and the tailnet address must not enter
# this repository, so a NAT (network address translation) rule sends port 53
# arriving on tailscale0 to Blocky's LAN address instead. The source address
# is kept, so Blocky sees, logs and names the tailnet device.
#
# The firewall admits port 53 on tailscale0; the tailnet's access policy, not
# the firewall, decides which devices get that far: Alex's devices and the
# household user's, not the friends the nuc is shared with for games
# (ADR 0011).
{ config, lib, ... }:
let
  dnsCfg = config.homeserver.dns;
  cfg = dnsCfg.tailnet;
  blocky = builtins.head dnsCfg.listenAddresses;
  # Both protocols, port 53, to an address of the nuc's own. `fib daddr type
  # local` keeps the rules off anything the nuc would route, and off
  # Tailscale's resolver, 100.100.100.100, which is not a local address.
  toBlocky = "fib daddr type local meta l4proto { udp, tcp } th dport 53 dnat ip to ${blocky}";
in
{
  options.homeserver.dns.tailnet.enable = lib.mkEnableOption ''
    Blocky for the tailnet: port 53 arriving on tailscale0 goes to Blocky's
    LAN address (the first of `homeserver.dns.listenAddresses`). Does
    nothing while that list is empty, which turns the DNS server off
  '';

  # Off with the DNS server itself, which an empty `listenAddresses` means
  # everywhere in this module: there is no Blocky to send anything to.
  config = lib.mkIf (cfg.enable && dnsCfg.listenAddresses != [ ]) {
    networking.nftables.tables.tailnet-dns = {
      family = "ip";
      content = ''
        chain prerouting {
          type nat hook prerouting priority dstnat; policy accept;
          iifname "tailscale0" ${toBlocky}
        }
        # The nuc's own lookups to its tailnet address, which travel over lo
        # rather than tailscale0: the tailnet path's probe
        # (modules/observability/probes.nix) asks there.
        chain output {
          type nat hook output priority -100; policy accept;
          ip daddr 100.64.0.0/10 ${toBlocky}
        }
      '';
    };

    # Unbound can look up any tailnet device's name, for the query log
    # (./unbound.nix), but a device allowed port 53 must not read them back by
    # walking the address range. Blocky's special-use names (RFC 6598: Request
    # for Comments 6598) answer every reverse lookup in 100.64.0.0/10 with "no
    # such name" before it reaches Unbound; Blocky's own lookups of who is
    # asking don't pass through there. On by default, and set here because
    # turning it off would open the names (tests/tailscale.py checks).
    services.blocky.settings.specialUseDomains.enable = lib.mkDefault true;

    networking.firewall.interfaces.tailscale0 = {
      allowedUDPPorts = [ 53 ];
      allowedTCPPorts = [ 53 ];
    };
  };
}
