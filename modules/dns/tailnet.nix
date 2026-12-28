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
{
  config,
  lib,
  pkgs,
  ...
}:
let
  dnsCfg = config.homeserver.dns;
  cfg = dnsCfg.tailnet;
  blocky = builtins.head dnsCfg.listenAddresses;
  # Both protocols, port 53, to an address of the nuc's own. `fib daddr type
  # local` keeps the rules off anything the nuc would route, and off
  # Tailscale's resolver, 100.100.100.100, which is not a local address.
  toBlocky = "fib daddr type local meta l4proto { udp, tcp } th dport 53 dnat ip to ${blocky}";
  targetsDir = "/run/dns-tailnet";
in
{
  options.homeserver.dns.tailnet.targetsFile = lib.mkOption {
    type = lib.types.str;
    default = "${targetsDir}/targets.json";
    readOnly = true;
    description = ''
      The Prometheus `file_sd` file naming the nuc's tailnet address, with the
      label `server="nuc-tailnet"`, for the DNS probes
      (modules/observability/probes.nix).
    '';
  };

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

    networking.firewall.interfaces.tailscale0 = {
      allowedUDPPorts = [ 53 ];
      allowedTCPPorts = [ 53 ];
    };

    # The probe's target, known only once Tailscale is up and kept out of this
    # repository, so a timer writes it for Prometheus to read at run time.
    homeserver.notify.units = [ "dns-tailnet-targets" ];

    # Made at boot, before Prometheus starts watching it.
    systemd.tmpfiles.rules = [ "d ${targetsDir} 0755 root root -" ];

    systemd.services.dns-tailnet-targets = {
      description = "Write the nuc's tailnet address for the DNS probes";
      serviceConfig.Type = "oneshot";
      path = [
        config.services.tailscale.package
        pkgs.coreutils
        pkgs.jq
      ];
      # No address (Tailscale down or logged out) is a result, an empty list,
      # not an error of this unit: DnsTailnetProbeMissing reports it.
      script = ''
        address=$(timeout 20 tailscale ip -4 2>/dev/null) || address=
        # Written beside the target and renamed, so never read half-written.
        tmp=$(mktemp ${targetsDir}/.targets.XXXXXX)
        jq -n --arg address "$address" \
          'if $address == "" then [] else [{targets: [$address], labels: {server: "nuc-tailnet"}}] end' \
          > "$tmp"
        chmod 0644 "$tmp"
        mv "$tmp" ${cfg.targetsFile}
      '';
    };

    systemd.timers.dns-tailnet-targets = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "20s";
        OnUnitActiveSec = "1min";
      };
    };
  };
}
