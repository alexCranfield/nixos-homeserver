# Unbound, the recursive resolver behind Blocky, ticket #164.
#
# Asks the root, TLD (top-level domain) and authoritative servers itself, so
# no public resolver sees the house's lookups, and validates DNSSEC (DNS
# Security Extensions) signatures with the root trust anchor. It answers
# Blocky alone, on 127.0.0.1 (./default.nix).
#
# It also finds the names of the devices asking, for the query log: Blocky's
# clientLookup takes one upstream, but the LAN's (local area network's) names
# are the router's and the tailnet's are Tailscale's. So Blocky asks here, and
# the reverse zones below are forwarded to whichever knows them.
#
# Settings checked against unbound.conf(5) of Unbound 1.26.1.
{
  config,
  lib,
  ...
}:
let
  cfg = config.homeserver.dns;

  # The LAN's reverse zone, part of 168.192.in-addr.arpa, which Unbound
  # otherwise answers itself with "no such name".
  lanZone = "1.168.192.in-addr.arpa.";
  # The tailnet's: 100.64.0.0/10 is 64 zones, 64.100 to 127.100.
  tailnetZones = lib.optionals cfg.tailnet.enable (
    map (n: "${toString n}.100.in-addr.arpa.") (lib.range 64 127)
  );
  # Tailscale's own resolver. It answers on the nuc although the nuc doesn't
  # use Tailscale's DNS settings (`--accept-dns=false`).
  tailscaleResolver = "100.100.100.100";
in
{
  options.homeserver.dns.insecureDomains = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "broken-dnssec.example" ];
    description = ''
      Real domains whose DNSSEC is broken by their owner, so validation
      fails and they don't resolve. Unbound skips validation for these
      (`domain-insecure`) and keeps enforcing it everywhere else. Added by
      hand when one breaks, never pre-emptively.
    '';
  };

  config = lib.mkIf (cfg.listenAddresses != [ ]) {
    # Unbound's cache, recursion time and DNSSEC failures for Prometheus
    # (modules/observability/default.nix scrapes it), through the control
    # socket. A local socket uses no TLS (Transport Layer Security), so the
    # certificate files the exporter defaults to are switched off. It runs as
    # the unbound user, which owns the socket, and listens on loopback only.
    services.prometheus.exporters.unbound = {
      enable = true;
      listenAddress = "127.0.0.1";
      unbound = {
        host = "unix://${config.services.unbound.localControlSocketPath}";
        ca = null;
        certificate = null;
        key = null;
      };
    };

    # Failures post to the alerts channel (modules/base/notify.nix).
    homeserver.notify.units = [ "prometheus-unbound-exporter" ];

    services.unbound = {
      enable = true;
      # The nuc's own resolver stays the router (hosts/nuc/network.nix).
      resolveLocalQueries = false;
      # DNSSEC validation: fetch and keep the root key up to date. Enforced:
      # a bogus answer is SERVFAIL, never passed on (no val-permissive-mode).
      enableRootTrustAnchor = true;
      # The control socket, for the Prometheus exporter below.
      localControlSocketPath = "/run/unbound/unbound.ctl";
      settings.server = {
        interface = [ "127.0.0.1@${toString cfg.unboundPort}" ];
        access-control = [ "127.0.0.0/8 allow" ];
        # Two threads; the caches' slabs are left to Unbound, which sets
        # them to a power of two near the thread count.
        num-threads = 2;
        # Room for the house's names well beyond the 4 MB defaults.
        msg-cache-size = "64m";
        rrset-cache-size = "128m";
        # Refresh popular names before they expire.
        prefetch = true;
        # Serve stale answers when the authoritative servers can't be
        # reached (RFC 8767: Request for Comments 8767, serve-stale): try for
        # a fresh answer for 1.8 seconds first, and never serve one expired
        # more than a day. Both are 1.26's defaults, set so they stay put.
        serve-expired = true;
        serve-expired-ttl = 86400;
        serve-expired-client-timeout = 1800;
        # Answer "no such name" from the signed NSEC (Next Secure) records
        # already cached, without asking again. Also 1.26's default.
        aggressive-nsec = true;
        # DNS rebinding protection: a public name may not answer with a
        # private address, which would let a web page reach devices on the
        # LAN through the browser. home.arpa goes from Blocky to the
        # router, not here, so it keeps its own; reverse lookups answer with
        # names, which this doesn't touch.
        private-address = [
          "10.0.0.0/8"
          "172.16.0.0/12"
          "192.168.0.0/16"
          "169.254.0.0/16"
          "fd00::/8"
          "fe80::/10"
        ];
        # Say in the journal why a lookup failed, DNSSEC failures included.
        log-servfail = true;
        # Per-type and per-code counters for the exporter.
        extended-statistics = true;
        # The forwarded reverse zones are unsigned, and checking that would
        # need the internet: without this, an outage would lose the names too.
        domain-insecure = map (domain: ''"${lib.removeSuffix "." domain}."'') (
          cfg.insecureDomains ++ [ lanZone ] ++ tailnetZones
        );
        # NXDOMAIN (no such name) tells Firefox not to switch on its own DNS
        # over HTTPS, which would go around the blocking. Pi-hole answered
        # this by default.
        #
        # The rest lets the forwarded reverse zones past Unbound's built-in
        # empty ones: `nodefault` removes a built-in zone of exactly that
        # name, `transparent` opens part of one (unbound.conf(5)).
        local-zone = [
          ''"use-application-dns.net." always_nxdomain''
          ''"${lanZone}" transparent''
        ]
        ++ map (zone: ''"${zone}" nodefault'') tailnetZones;
      };
      settings.forward-zone = [
        {
          name = lanZone;
          forward-addr = config.homeserver.network.router;
        }
      ]
      ++ map (name: {
        inherit name;
        forward-addr = tailscaleResolver;
      }) tailnetZones;
    };
  };
}
