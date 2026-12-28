# Who is asking: the names of the devices in the query log, tickets #164 and
# #225.
#
# Blocky's clientLookup takes one upstream, but the LAN's (local area
# network's) device names are the router's and the tailnet's are Tailscale's.
# So Blocky asks this small dnsmasq, on loopback, which passes a reverse
# lookup to whichever of the two knows the address and refuses everything
# else.
#
# Not Unbound, which every lookup ends up at, the tenant VMs' (virtual
# machines') too (modules/tenants/dns.nix): knowing these names there would
# leave a single Blocky setting between them and anyone who asks. Nothing but
# clientLookup uses this one, so no device's question reaches it.
{ config, lib, ... }:
let
  cfg = config.homeserver.dns;
in
{
  options.homeserver.dns.clientNamesPort = lib.mkOption {
    type = lib.types.port;
    default = 5336;
    description = "The device-name resolver's port, on 127.0.0.1.";
  };

  config = lib.mkIf (cfg.listenAddresses != [ ]) {
    # Failures post to the alerts channel (modules/base/notify.nix).
    homeserver.notify.units = [ "dnsmasq" ];

    services.dnsmasq = {
      enable = true;
      # The nuc's own resolver stays the router (hosts/nuc/network.nix).
      resolveLocalQueries = false;
      settings = {
        port = cfg.clientNamesPort;
        listen-address = "127.0.0.1";
        bind-interfaces = true;
        # Only the servers below: not /etc/resolv.conf's, nor /etc/hosts.
        no-resolv = true;
        no-hosts = true;
        rev-server = [
          "192.168.1.0/24,${config.homeserver.network.router}"
        ]
        # Tailscale's own resolver. It answers on the nuc although the nuc
        # doesn't take Tailscale's DNS (Domain Name System) settings
        # (`--accept-dns=false`).
        ++ lib.optional cfg.tailnet.enable "100.64.0.0/10,100.100.100.100";
      };
    };

    # So that a boot's first lookups find it: Blocky keeps a failed name
    # lookup for an hour.
    systemd.services.blocky.after = [ "dnsmasq.service" ];
  };
}
